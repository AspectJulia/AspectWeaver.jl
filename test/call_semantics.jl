using Logging

# These fixtures execute their complete enclosing lexical bodies at top level.
complete_call_weave(ex, aspects; kwargs...) =
    public_weave(ex, aspects; call_scope = :complete, kwargs...)

@testset "WithArgs preserves native call evaluation" begin
    init = quote
        events = Any[]
        x = 3
        kwargs = (x = 3, y = 4)
        positions = (1, 2)
        f = (args...; kwargs...) -> (push!(events, :f); (args, (; kwargs...)))
        mark(label, value) = (push!(events, label); value)
        factory() = (push!(events, :callee); f)
        oldf(x) = (push!(events, :old); x)
        newf(x) = (push!(events, :new); x+10)
    end
    noop = @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> nothing))
    cases = [
        (:(f(; x)), @PointcutCallFunction(:f)),
        (:(f(; kwargs...)), @PointcutCallFunction(:f)),
        (:(f(positions...; x = 3)), @PointcutCallFunction(:f)),
        (:(f(positions...; kwargs..., z = 5)), @PointcutCallFunction(:f)),
        (:(identity(1::String)), @PointcutCallFunction(:identity)),
        (quote
            f = oldf
            f((global f = newf; 1))
        end, @PointcutCallFunction(:f)),
        (
            :(factory()(mark(:pos, 1); x = mark(:kw, 2))),
            @PointcutXPath("//call[not(@name)]")
        ),
        (:(Base.identity(mark(:pos, 3))), @PointcutCallFunction(:Base)),
        (:(map([1, 2]) do x
            ;x+1;
        end), @PointcutCallFunction(:map)),
        (:(identity(identity(3))), @PointcutCallFunction(:identity)),
        (quote
            function caller()
                local x = 1
                identity(begin
                    x = 2
                end)
                capture = () -> x
                (x, capture())
            end
            caller()
        end, @PointcutCallFunction(:identity)),
        (quote
            x = 1
            identity(begin
                x = 2
            end)
            x
        end, @PointcutCallFunction(:identity))
    ]
    for (i, (body, pc)) in enumerate(cases)
        fixture = (; init, body = Expr(:block, body), observe = :(copy(events)))
        result = compare_fixture(
            fixture;
            transform = ex -> complete_call_weave(ex, [Aspect(pc, noop)])
        )
        @test result.transformed.input_unchanged
        @test result.original.exception_type === (i == 5 ? TypeError : nothing)
        i == 11 && @test result.original.value == (2, 2)
        i == 12 && @test result.original.value == 2
    end
    @test_throws ArgumentError complete_call_weave(
        Expr(:block, :(f.([1, 2]))),
        [Aspect(@PointcutCallFunction(:f), noop)]
    )
end

@testset "Indexed callees retain native evaluation and captured references" begin
    init = quote
        events = Any[]
        mark(label, value) = (push!(events, label); value)
        f(args...; kwargs...) = (push!(events, :target); (args, (; kwargs...)))
        g(args...; kwargs...) = (push!(events, :replacement); nothing)
        fs = [f, f]
        matrix = fill(f, 2, 2)
        arrays = [fs]
        holder = (functions = fs,)
        positions = (1, 2)
        keys = (k = 3,)
        fail(label) = (push!(events, label); error(string(label)))
        struct IndexValues
            throws::Bool
        end
        Base.IteratorSize(::Type{IndexValues}) = Base.SizeUnknown()
        Base.iterate(xs::IndexValues) =
            (push!(events, :iterate); xs.throws && error("iterate"); (1, nothing))
        Base.iterate(::IndexValues, ::Nothing) = nothing
        struct FunctionTable end
        Base.lastindex(::FunctionTable) = (push!(events, :lastindex); 1)
        Base.getindex(::FunctionTable, i) =
            (push!(events, :getindex); i == 1 ? f : fail(:getindex))
        table = FunctionTable()
    end
    noop = @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> nothing))
    cases = [
        (:(fs[mark(:index, 1)](mark(:arg, 2); k = mark(:kw, 3))), :fs),
        (:(matrix[mark(:row, 1), mark(:column, 2)](positions...; keys...)), :matrix),
        (:(matrix[IndexValues(false)..., mark(:later, 1)](2)), :matrix),
        (:(matrix[IndexValues(true)..., mark(:later, 1)](2)), :matrix),
        (:(matrix[IndexValues(false)..., fail(:later)](2)), :matrix),
        (:(matrix[(1,)..., end](2)), :matrix),
        (:(table[end](mark(:arg, 2))), :table),
        (:(table[2](mark(:arg, 2))), :table),
        (:(fs[1](positions...; keys..., k = 4)), :fs),
        (:(fs[1](positions...; k = 4, keys...)), :fs),
        (:(arrays[mark(:outer, 1)][end](2)), :arrays),
        (:(holder.functions[begin](2)), :holder),
        (:(fs[(1,)...](2)), :fs),
        # The splatted index rebinds the base before Julia reads it.
        (:(fs[(fs=[g]; (1,))...](2)), :fs),
        (:(fs[(1:end)[2]](2)), :fs),
        (:(fs[1:2][end](2)), :fs),
        (:(matrix[:, 1][end](2)), :matrix),
        (:(fs[mark(:index, 9)](mark(:arg, 2))), :fs),
        (:(fs[fail(:index)](mark(:arg, 2))), :fs),
        (:(fs[mark(:index, 1)](fail(:arg))), :fs),
        (:(fs[1](2; k = fail(:kw))), :fs),
        (:(fs[1](mark(:arg, 1)::String)), :fs),
        (:(fs[1](begin
            fs[1] = g
            2
        end)), :fs),
        (quote
            function caller()
                x = 1
                fs[(x = 2; 1)](x)
                x
            end
            caller()
        end, :fs)
    ]
    for (body, name) in cases
        fixture = (; init, body = Expr(:block, body), observe = :(copy(events)))
        result = compare_fixture(
            fixture;
            transform = ex ->
                complete_call_weave(ex, [Aspect(@PointcutCallFunction(name), noop)])
        )
        @test result.transformed.input_unchanged
    end
    record = @AdviceBeforeWithArgs(
        :mutable,
        jp -> :((refs, info) -> push!(events, (refs, info)))
    )
    for (body, name, expected) in (
        (
            :(matrix[1, end](positions...; keys...)),
            :matrix,
            [(type = :index, value = (1, 2))]
        ),
        (
            :(arrays[1][end](2)),
            :arrays,
            [(type = :index, value = 1), (type = :index, value = 2)]
        ),
        (
            :(holder.functions[begin](2)),
            :holder,
            [(type = :field, value = :functions), (type = :index, value = 1)]
        ),
        (:(fs[(1,)...](2)), :fs, [(type = :index, value = (1,))])
    )
        result = run_fixture(
            (; init, body = Expr(:block, body), observe = :(copy(events)));
            transform = ex ->
                complete_call_weave(ex, [Aspect(@PointcutCallFunction(name), record)])
        )
        @test result.exception === nothing
        refs, info = result.observation[1]
        @test refs == expected
        @test info.args == (name == :matrix ? [1, 2] : [2])
        @test info.kargs == (name == :matrix ? Dict(:k=>3) : Dict())
    end
    for failure in (:index, :argument, :target)
        body =
            failure == :index ? :(fs[fail(:index)](2)) :
            failure == :argument ? :(fs[1](fail(:argument))) : :(fs[1]())
        # A selected target can throw after a fully resolved call frame.
        target_init = quote
            $init
            fs = [() -> fail(:target)]
        end
        after = @AdviceAfterThrowingWithArgs(
            :mutable,
            jp -> :((e, refs, info) -> push!(events, (:throwing, refs, info)))
        )
        result = run_fixture(
            (init = target_init, body = Expr(:block, body), observe = :(copy(events)));
            transform = ex ->
                complete_call_weave(ex, [Aspect(@PointcutCallFunction(:fs), after)])
        )
        @test result.exception_type === ErrorException
        captured = result.observation[end]
        @test captured[1] == :throwing
        @test isnothing(captured[2]) == (failure != :target)
        @test isnothing(captured[3]) == (failure != :target)
        if failure == :target
            @test captured[2] == [(type = :index, value = 1)]
            @test isempty(captured[3].args)
        end
    end
end

@testset "WithArgs forwards resolved argument values" begin
    fixture = (
        init = quote
            events = Any[]
            f(args...; kwargs...) = sum(args) + sum(values(kwargs))
        end,
        body = Expr(:block, :(f((1, 2)...; (x = 3,)..., y = 4))),
        observe = :(copy(events))
    )
    advice = @AdviceBeforeWithArgs(
        :mutable,
        jp -> :((refs, info) -> push!(events, (info.args, info.kargs)))
    )
    result = run_fixture(
        fixture;
        transform = ex ->
            complete_call_weave(ex, [Aspect(@PointcutCallFunction(:f), advice)])
    )
    @test result.exception === nothing
    @test result.value == 10
    @test result.observation == [([1, 2], Dict(:x => 3, :y => 4))]
end

@testset "WithArgs rejects lowering-only callees" begin
    code = quote
        version() = ccall(:jl_ver_major, Cint, ())
    end
    advice = @AdviceBeforeWithArgs(:typed, jp -> :(info -> nothing))
    err = try
        complete_call_weave(code, [Aspect(@PointcutCallFunction(:ccall), advice)])
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("ccall", err.msg)
    # Selection-time validation rejects the call form before emit builds a frame.
    diagnostics = WeaveDiagnostic[]
    skipped = with_logger(NullLogger()) do
        weave(
            code,
            [Aspect(@PointcutCallFunction(:ccall), advice)];
            strict = false,
            diagnostics,
            call_scope = :complete
        )
    end
    @test occursin("ccall", only(filter(d -> d.kind == :unsupported, diagnostics)).message)
    skipped_scope = Module(gensym(:Ccall))
    Core.eval(skipped_scope, skipped)
    @test Core.eval(skipped_scope, :(version())) == Base.VERSION.major
    # Ordinary advice keeps the native ccall syntax untouched.
    plain = @AdviceBefore(jp -> :(() -> nothing))
    woven = complete_call_weave(code, [Aspect(@PointcutCallFunction(:ccall), plain)])
    scope = Module(gensym(:Ccall))
    Core.eval(scope, woven)
    @test Core.eval(scope, :(version())) == Base.VERSION.major
end

@testset "Framed Advice rejects constructor new" begin
    init = quote
        events = Any[]
        mark(x) = (push!(events, x); x)
    end
    constructors = (:(new(1)), :(new(x)), :(new(mark(x))))
    cell(ctor) = Expr(:block, :(struct Cell
        value
        function Cell(x)
            $ctor
        end
    end), :((Cell(2).value, Cell(3).value)))
    parametric = Expr(:block, :(struct Box{T}
        value::T
        Box(x::T) where {T} = new{T}(x)
    end), :(Box(4).value))
    news = PC(:call_function; pattern = :new)
    calls = PC(:call_function)
    noop = @AdviceBefore(_ -> :(() -> nothing))
    framed(pc) = [
        [Aspect(pc, @AdviceBeforeWithArgs(:typed, _ -> :((refs, info) -> nothing)))],
        [Aspect(pc, @AdviceAfterWithArgs(:mutable, _ -> :((refs, info) -> nothing)))],
        [Aspect(pc, @AdviceAround(_ -> :(p -> p())))],
        [
            Aspect(
                pc,
                @AdviceAroundWithArgs(_ -> :((p, refs, info) -> p(info.args, info.kargs)))
            )
        ],
        [Aspect(pc & RuntimeIf(:always), noop)],
        [Aspect(pc & RuntimeArgs(:Any), noop)],
        [Aspect(pc & CFlow(PC(:call_function; pattern = :Cell)), noop)],
        [Aspect(PC(:call_function; pattern = :absent) & CFlow(pc), noop)]
    ]
    cases = [
        [(cell(ctor), news) for ctor in constructors]
        # Other calls in a struct body with non-literal operands are not framed there.
        [(cell(ctor), calls) for ctor in constructors[1:2]]
        [(parametric, calls)]
    ]
    for (body, pc) in cases, aspects in framed(pc)
        fixture = (; init = :(always(_...) = true; $init), body, observe = :(copy(events)))
        err = try
            complete_call_weave(deepcopy(body), aspects)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("constructor `new`", err.msg)
        # strict=false skips only the constructor site; the program stays native.
        diagnostics = WeaveDiagnostic[]
        result = compare_fixture(
            fixture;
            transform = ex -> with_logger(NullLogger()) do
                weave(ex, aspects; strict = false, diagnostics, call_scope = :complete)
            end
        )
        @test result.original.exception === nothing
        @test any(
            d -> d.kind == :unsupported && occursin("constructor `new`", d.message),
            diagnostics
        )
    end

    # Advice without a frame keeps the native constructor call.
    for (body, pc) in cases
        fixture = (; init, body, observe = :(copy(events)))
        aspects = [
            Aspect(pc, @AdviceBefore(_ -> :(() -> push!(events, :before)))),
            Aspect(pc, @AdviceAfter(_ -> :(() -> push!(events, :after))))
        ]
        result = run_fixture(fixture; transform = ex -> complete_call_weave(ex, aspects))
        native = run_fixture(fixture)
        @test result.exception === nothing
        @test isequal(result.value, native.value)
        @test typeof(result.value) === typeof(native.value)
        @test count(==(:before), result.observation) >= 2 - (body === parametric)
        @test filter(e -> !(e in (:before, :after)), result.observation) ==
              native.observation
    end

    # A user function named `new` and a qualified `new` remain ordinary calls.
    helpers = (:(events = Any[]), :(always(_...) = true), :(module Helpers
    new(x) = x * 10
    end))
    user = (
        init = Expr(:toplevel, helpers..., :(new(x) = (push!(events, (:new, x)); x + 1))),
        body = Expr(:block, :(new(1) + new(2))),
        observe = :(copy(events))
    )
    qualified = (
        init = Expr(:toplevel, helpers...),
        body = Expr(:block, :(struct Cell
            value
            Cell(x) = new(Helpers.new(x))
        end), :(Cell(2).value)),
        observe = :(copy(events))
    )
    for (fixture, pc, expected) in (
        (user, news, [(1,), (:new, 1), (2,), (:new, 2)]),
        (qualified, PC(:call_function; pattern = :Helpers), [(2,)])
    )
        aspects = [
            Aspect(
                pc,
                @AdviceBeforeWithArgs(
                    :typed,
                    _ -> :((refs, info) -> push!(events, info.args))
                )
            ),
            Aspect(pc & RuntimeIf(:always), noop)
        ]
        result = run_fixture(fixture; transform = ex -> complete_call_weave(ex, aspects))
        native = run_fixture(fixture)
        @test result.exception === nothing
        @test isequal(result.value, native.value)
        @test result.observation == expected
        around = run_fixture(
            fixture;
            transform = ex ->
                complete_call_weave(ex, [Aspect(pc, @AdviceAround(_ -> :(p -> p())))])
        )
        @test isequal(around.value, native.value)
        @test around.observation == native.observation
    end
end

@testset "WithArgs on a pipe's right-hand call reads that call's arguments" begin
    init = quote
        events = Any[]
        mark(label, value) = (push!(events, label); value)
        f(x) = (push!(events, :f); x + 1)
        fs = [f]
        holder = (; f)
    end
    fixture(body) = (; init, body = Expr(:block, body), observe = :(copy(events)))
    weave_with(advice, name) =
        ex -> complete_call_weave(ex, [Aspect(@PointcutCallFunction(name), advice)])
    # Native and woven runs agree on everything except the advice's own records.
    function compare_native(body, transform)
        native = run_fixture(fixture(body))
        woven = run_fixture(fixture(body); transform)
        @test isequal(native.value, woven.value)
        @test native.exception_type === woven.exception_type
        @test native.observation == filter(e -> !(e isa Tuple), woven.observation)
        @test woven.input_unchanged
        (; native, woven, records = filter(e -> e isa Tuple, woven.observation))
    end
    record(layout) =
        layout == :typed ?
        @AdviceBeforeWithArgs(
            :typed,
            jp -> :((refs, info) -> push!(events, (:before, refs, info.args, info.kargs)))
        ) :
        @AdviceBeforeWithArgs(
            :mutable,
            jp -> :((refs, info) -> push!(events, (:before, refs, info.args, info.kargs)))
        )
    for layout in (:typed, :mutable)
        empty_refs = layout == :typed ? () : []
        args(values...) = layout == :typed ? values : Any[values...]
        for (body, name, refs, values) in (
            (:(mark(:x, 4) |> sqrt), :sqrt, empty_refs, (4,)),
            (:(mark(:x, 4) |> holder.f), :holder, [(type = :field, value = :f)], (4,)),
            (:(mark(:x, 4) |> fs[mark(:i, 1)]), :fs, [(type = :index, value = 1)], (4,)),
            (
                :(mark(:x, 4) |> holder.fs_missing),
                :holder,
                [(type = :field, value = :fs_missing)],
                nothing
            )
        )
            (; woven, records) = compare_native(body, weave_with(record(layout), name))
            if isnothing(values)
                @test !isnothing(woven.exception)
                @test isempty(records)
                continue
            end
            @test woven.exception === nothing
            @test length(records) == 1
            _, seen_refs, seen_args, seen_kargs = only(records)
            @test collect(seen_refs) == collect(refs)
            @test seen_args == args(values...)
            @test isempty(seen_kargs)
        end
        # The pipe itself still receives both operands.
        (; woven, records) = compare_native(:(4 |> fs[1]), weave_with(record(layout), :|>))
        @test woven.value == 5
        _, seen_refs, seen_args, _ = only(records)
        @test isempty(seen_refs)
        @test seen_args == args(4, Core.eval(woven.scope, :f))
    end
    # Exit advice on the right-hand call: a failing index is observed without
    # argument information, a failing target with the selected call's arguments.
    after = @AdviceAfterThrowingWithArgs(
        :mutable,
        jp -> :((e, refs, info) -> push!(events, (:throwing, refs, info)))
    )
    for (body, resolved) in ((:(4 |> fs[2]), false), (:("a" |> fs[1]), true))
        (; woven, records) = compare_native(body, weave_with(after, :fs))
        @test !isnothing(woven.exception)
        _, refs, info = only(records)
        if resolved
            @test refs == [(type = :index, value = 1)]
            @test info.args == ["a"]
        else
            @test isnothing(refs) && isnothing(info)
        end
    end
    # Advice without arguments on the right-hand call keeps its behavior.
    plain = @AdviceBefore(jp -> :(() -> push!(events, :plain)))
    for body in (:(mark(:x, 4) |> fs[mark(:i, 1)]), :(4 |> sqrt))
        name = body.args[3] == :sqrt ? :sqrt : :fs
        result = run_fixture(fixture(body); transform = weave_with(plain, name))
        native = run_fixture(fixture(body))
        @test result.value == native.value
        @test result.observation == [:plain; native.observation]
    end
end

@testset "Indexed callees keep keyword indices" begin
    init = quote
        events = Any[]
        mark(label, value) = (push!(events, label); value)
        f(x) = (push!(events, :f); x + 1)
        struct KeyedTable end
        Base.getindex(::KeyedTable, i...; k = 0, kw...) =
            (push!(events, (:get, i, k, (; kw...))); f)
        Base.firstindex(::KeyedTable) = 100
        Base.lastindex(::KeyedTable) = 200
        Base.firstindex(::KeyedTable, d) = 100 + d
        Base.lastindex(::KeyedTable, d) = 200 + d
        table = KeyedTable()
        tables = [table]
    end
    record(layout) =
        layout == :typed ?
        @AdviceBeforeWithArgs(
            :typed,
            jp -> :((refs, info) -> push!(events, (:refs, refs, info.args)))
        ) :
        @AdviceBeforeWithArgs(
            :mutable,
            jp -> :((refs, info) -> push!(events, (:refs, refs, info.args)))
        )
    cases = [
        (
            :(tables[mark(:base, 1)][k=mark(:k, 3)](mark(:arg, 1))),
            [(type = :index, value = 1), (type = :index, value = (), kargs = (k = 3,))]
        ),
        (
            :(tables[mark(:base, 1)][mark(:i, 1), mark(:s, (2, 3))..., k=mark(:k, 4)](1)),
            [
                (type = :index, value = 1),
                (type = :index, value = (1, 2, 3), kargs = (k = 4,))
            ]
        ),
        (
            :(tables[mark(:base, 1)][k=mark(:k, 4), mark(:i, 1), mark(:s, (2,))...](1)),
            [(type = :index, value = 1), (type = :index, value = (1, 2), kargs = (k = 4,))]
        ),
        (
            :(tables[mark(:base, 1)][mark(:i, 1), k=mark(:k, end)](1)),
            [(type = :index, value = 1), (type = :index, value = 1, kargs = (k = 202,))]
        ),
        (:(table[k=begin, 1, 2](1)), [(type = :index, value = (1, 2), kargs = (k = 101,))]),
        (:(table[k=1, end](1)), [(type = :index, value = 202, kargs = (k = 1,))]),
        (
            :(table[var"end"=mark(:k, 1)](1)),
            [(type = :index, value = (), kargs = (var"end" = 1,))]
        ),
        (
            :(tables[mark(:base, 1)][mark(:s, (1,))..., var"end"=mark(:k, end)](1)),
            [
                (type = :index, value = 1),
                (type = :index, value = (1,), kargs = (var"end" = 202,))
            ]
        ),
        (
            :(tables[mark(:base, 1)][mark(:s, (1,))..., var"end"=mark(:k, 1)](1)),
            [
                (type = :index, value = 1),
                (type = :index, value = (1,), kargs = (var"end" = 1,))
            ]
        ),
        (
            :(mark(:x, 1) |> tables[mark(:base, 1)][mark(:i, 1), k=mark(:k, end)]),
            [(type = :index, value = 1), (type = :index, value = 1, kargs = (k = 202,))]
        )
    ]
    for layout in (:typed, :mutable), (body, expected) in cases
        native = run_fixture((; init, body = Expr(:block, body), observe = :(copy(events))))
        woven = run_fixture(
            (; init, body = Expr(:block, body), observe = :(copy(events)));
            transform = ex -> complete_call_weave(
                ex,
                [
                    Aspect(
                        @PointcutCallFunction(:tables) | @PointcutCallFunction(:table),
                        record(layout)
                    )
                ]
            )
        )
        @test native.exception === nothing
        @test woven.exception === nothing
        @test isequal(native.value, woven.value)
        records = filter(e -> e isa Tuple && e[1] == :refs, woven.observation)
        @test native.observation ==
              filter(e -> !(e isa Tuple && e[1] == :refs), woven.observation)
        @test length(records) == 1
        @test collect(only(records)[2]) == expected
        @test woven.input_unchanged
    end
end

@testset "Indexed callees keep views under an outer @views" begin
    init = quote
        events = Any[]
        mark(label, value) = (push!(events, label); value)
        fs = Function[(()->1), (()->2)]
        ms = Function[(() -> 1) (() -> 2); (() -> 3) (() -> 4)]
        nested = [Function[(()->1), (()->2)]]
        ix = (1, 1:2)
    end
    cases = [
        :(Base.@views fs[mark(:r, 1:2)][(fs[1] = (() -> 9); mark(:i, 1))]()),
        :(Base.@views fs[begin:end][(fs[1] = (() -> 9); mark(:i, 1))]()),
        :(Base.@views ms[mark(:s, ix)...][(ms[1, 1] = (() -> 9); mark(:i, 1))]()),
        :(Base.@views ms[1, begin:end][(ms[1, 1] = (() -> 9); mark(:i, end - 1))]()),
        :(Base.@views nested[1][1:2][(nested[1][1] = (() -> 9); 1)]()),
        :(fs[mark(:r, 1:2)][(fs[1] = (() -> 9); mark(:i, 1))]())
    ]
    pc =
        @PointcutCallFunction(:fs) | @PointcutCallFunction(:ms) |
        @PointcutCallFunction(:nested)
    advices = [
        @AdviceBeforeWithArgs(:typed, _ -> :((refs, info) -> 0)),
        @AdviceBeforeWithArgs(:mutable, _ -> :((refs, info) -> 0)),
        @AdviceAround(_ -> :(proceed -> proceed()))
    ]
    for advice in advices, (i, body) in enumerate(cases)
        fixture = (; init, body = Expr(:block, body), observe = :(copy(events)))
        result = compare_fixture(
            fixture;
            transform = ex -> complete_call_weave(ex, [Aspect(pc, advice)])
        )
        @test result.original.exception === nothing
        @test result.transformed.input_unchanged
        expected = i == length(cases) ? 1 : 9
        @test result.original.value == expected
        @test result.transformed.value == expected
    end
end

@testset "Call frames keep integer literal powers" begin
    init = quote
        events = Any[]
        mark(label, value) = (push!(events, label); value)
        struct Power
            value::Int
        end
        Base.:^(p::Power, n::Integer) =
            (push!(events, (:pow, n)); Power(1000 * p.value + n))
        Base.literal_pow(::typeof(^), p::Power, ::Val{n}) where {n} =
            (push!(events, (:literal, n)); Power(p.value + n))
        struct Raise end
        (::Raise)(x, n) = (push!(events, (:raise, n)); x(n))
        Base.literal_pow(::Raise, x, ::Val{n}) where {n} =
            (push!(events, (:literal_raise, n)); x(n))
        n = -1
        always(info) = true
    end
    typed(ex) = :(
        let result = $ex
            (result isa Power ? result.value : result, nameof(typeof(result)))
        end
    )
    bodies = [
        :(mark(:base, 2) ^ -1),
        :(mark(:base, 2) ^ -2),
        :(mark(:base, 2.0) ^ 2),
        :(mark(:base, Power(1)) ^ 3),
        :((^)(mark(:base, Power(1)), -2)),
        :(mark(:base, 2.0) ^ n),
        :(mark(:base, Power(1)) ^ n),
        :(mark(:base, Power(1)) ^ 0x02),
        :(Base.:^(mark(:base, Power(1)), 2)),
        :(mark(:base, 2) ^ true),
        :(
            let (^) = (a, b) -> (push!(events, (:local, b)); a - b)
                mark(:base, 5) ^ 2
            end
        ),
        :(
            let (^) = Raise()
                (^)(mark(:base, k -> k + 1), 2)
            end
        ),
        :(
            let (^) = Raise()
                ^(2) do k
                    push!(events, :body)
                    k + 1
                end
            end
        ),
        :(
            let (^) = Raise()
                ^(n) do k
                    k + 1
                end
            end
        ),
        quote
            function local_power(x)
                (^) = (a, b) -> (push!(events, (:local, b)); a * b)
                x ^ -3
            end
            local_power(mark(:base, 4))
        end
    ]
    pc = @PointcutCallFunction(:^)
    noop = @AdviceBefore(_ -> :(() -> nothing))
    aspects = [
        [Aspect(pc, @AdviceBeforeWithArgs(:typed, _ -> :((refs, info) -> 0)))],
        [Aspect(pc, @AdviceBeforeWithArgs(:mutable, _ -> :((refs, info) -> 0)))],
        [Aspect(pc, @AdviceAround(_ -> :(p -> p())))],
        [
            Aspect(
                pc,
                @AdviceAroundWithArgs(jp -> :((p, refs, info) -> p(info.args, info.kargs)))
            )
        ],
        [Aspect(pc & RuntimeIf(:always), noop)],
        [Aspect(pc & CFlow(pc), noop)]
    ]
    for set in aspects, body in bodies
        fixture = (; init, body = typed(body), observe = :(copy(events)))
        result = compare_fixture(fixture; transform = ex -> complete_call_weave(ex, set))
        @test result.transformed.input_unchanged
        @test result.original.exception === nothing
        @test isequal(result.original.value, result.transformed.value)
    end

    # Advice reads the logical operands of the power.
    recorded = run_fixture(
        (; init, body = typed(:(mark(:base, 2) ^ -1)), observe = :(copy(events)));
        transform = ex -> complete_call_weave(
            ex,
            [
                Aspect(
                    pc,
                    @AdviceBeforeWithArgs(
                        :typed,
                        _ -> :((refs, info) -> push!(events, (info.args, info.kargs)))
                    )
                )
            ]
        )
    )
    @test recorded.value == (0.5, :Float64)
    @test recorded.observation == [:base, ((2, -1), (;))]

    # A proceed that keeps the literal exponent still calls `literal_pow`; replacing the
    # exponent (by value or type) or adding keywords calls `^` itself.
    around(args, kwargs = :((;))) =
        [Aspect(pc, @AdviceAround(_ -> :(p -> p($args, $kwargs))))]
    run_around(body, set) = run_fixture(
        (; init, body = typed(body), observe = :(copy(events)));
        transform = ex -> complete_call_weave(ex, set)
    )
    replaced = run_around(:(mark(:base, 2) ^ -1), around(:((3, -1))))
    @test replaced.value == (1 / 3, :Float64)
    replaced = run_around(:(mark(:base, Power(1)) ^ 3), around(:((Power(5), 3))))
    @test replaced.value == (8, :Power)
    @test replaced.observation == [:base, (:literal, 3)]
    replaced = run_around(:(mark(:base, Power(1)) ^ 3), around(:((Power(1), 4))))
    @test replaced.value == (1004, :Power)
    @test replaced.observation == [:base, (:pow, 4)]
    replaced = run_around(:(mark(:base, Power(1)) ^ 3), around(:((Power(1), Int8(3)))))
    @test replaced.value == (1003, :Power)
    @test replaced.observation == [:base, (:pow, 3)]
    replaced = run_around(:(mark(:base, 2) ^ -1), around(:((2, 2))))
    @test replaced.value == (4, nameof(Int))
    replaced = run_around(:(mark(:base, 2) ^ -1), around(:((2, -1)), :((k = 1,))))
    @test replaced.exception isa MethodError
    replaced = run_around(:(mark(:base, Power(1)) ^ 3), around(:((Power(1),))))
    @test replaced.exception isa MethodError
    # Once a layer replaces the exponent, inner layers keep calling `^`, whichever
    # layer is outermost.
    for (first, second) in (
            (around(:((Power(1), 4))), around(:((Power(2), 4)))),
            (around(:((Power(1), 4))), [Aspect(pc, @AdviceAround(_ -> :(p -> p())))]),
            (
                [
                    Aspect(
                        pc & RuntimeIf(:always),
                        @AdviceAround(_ -> :(p -> p((Power(1), 4), (;))))
                    )
                ],
                [Aspect(pc & RuntimeIf(:always), @AdviceAround(_ -> :(p -> p())))]
            )
        ),
        set in ([first; second], [second; first])

        nested = run_around(:(mark(:base, Power(1)) ^ 3), set)
        @test nested.exception === nothing
        @test nested.observation[2] == (:pow, 4)
    end

    # Without a replacement the frame result is inferred as the native one. A
    # replacement decides at run time whether the exponent is still the literal.
    for set in aspects[[1, 2, 3, 5, 6]]
        scope = Module(gensym(:LiteralPower))
        Core.eval(scope, init)
        Core.eval(scope, complete_call_weave(:(inverse(x) = x ^ -1), set))
        @test Base.invokelatest(Core.eval(scope, :inverse), 2) === 0.5
        @test Base.return_types(Core.eval(scope, :inverse), (Int,)) == [Float64]
    end

    # Calls that are not literal powers keep their frame code.
    function mentions_literal_pow(ex)
        ex isa GlobalRef && return ex.name in (:literal_pow, :literal_power_call)
        ex isa Expr && return any(mentions_literal_pow, ex.args)
        ex === :literal_pow
    end
    for set in aspects
        @test mentions_literal_pow(complete_call_weave(:(x ^ -1), set))
        @test !mentions_literal_pow(complete_call_weave(:(x ^ n), set))
        @test !mentions_literal_pow(complete_call_weave(:(x ^ 2.0), set))
    end
end

@testset "WithArgs call frames inherit the caller's inbounds context" begin
    # Pkg.test forces bounds checks, so the difference is visible only in a child
    # whose bounds checks follow `@inbounds`.
    code = raw"""
    using AspectWeaver
    prelude = quote
        const EVENTS = Symbol[]
        @inline probe(x) = (@boundscheck push!(EVENTS, :checked); x)
        # A keyword call whose own entry propagates the inbounds context.
        function probe(x, y; k = 0) end
        Base.@propagate_inbounds Core.kwcall(kw::NamedTuple, ::typeof(probe), x, y) =
            (@boundscheck push!(EVENTS, :keyword); x + y + kw.k)
        struct Table
            fs::Vector{Any}
        end
        Base.@propagate_inbounds Base.getindex(t::Table, i) =
            (@boundscheck push!(EVENTS, :index); t.fs[i])
        const TABLE = Table([probe])
    end
    code = quote
        run(f) = (empty!(EVENTS); r = f(); (r, typeof(r), copy(EVENTS)))
        (
            run(() -> @inbounds probe(1)),
            run(() -> probe(1)),
            run(() -> @inbounds probe(1, 2; k = 3)),
            run(() -> probe(1, 2; k = 3)),
            run(() -> @inbounds TABLE[1](1)),
            run(() -> TABLE[1](1))
        )
    end
    function outcome(aspects)
        m = Module()
        Core.eval(m, prelude)
        ex = macroexpand(m, code)
        isempty(aspects) || (ex = weave(ex, aspects; call_scope = :complete))
        Core.eval(m, ex)
    end
    pc = PC(:call_function; pattern = :probe) | PC(:call_function; pattern = :TABLE)
    noop = jp -> :((refs, info) -> nothing)
    println(Base.JLOptions().check_bounds == 0)
    println(repr(outcome([])))
    returned = jp -> :((value, refs, info) -> nothing)
    proceed = jp -> :((p, refs, info) -> p())
    for advice in (
        @AdviceBeforeWithArgs(:typed, noop),
        @AdviceAfterWithArgs(:typed, noop),
        @AdviceAfterReturningWithArgs(:typed, returned),
        @AdviceAroundWithArgs(:typed, proceed),
        @AdviceBeforeWithArgs(:mutable, noop),
        @AdviceAfterWithArgs(:mutable, noop),
        @AdviceAfterReturningWithArgs(:mutable, returned),
        @AdviceAroundWithArgs(:mutable, proceed)
    )
        println(repr(outcome([Aspect(pc, advice)])))
    end
    """
    project = dirname(Base.active_project())
    command = `$(Base.julia_cmd()) --startup-file=no --check-bounds=auto --project=$project -e $code`
    lines = split(chomp(child_stdout(command)), '\n')
    @test length(lines) == 10
    # The child's bounds checks follow `@inbounds` (`--check-bounds=auto`).
    @test lines[1] == "true"
    native = lines[2]
    @test native == repr((
        (1, Int, Symbol[]),
        (1, Int, [:checked]),
        (6, Int, Symbol[]),
        (6, Int, [:keyword]),
        # The index read is unchecked; the dynamically dispatched call is not inlined.
        (1, Int, [:checked]),
        (1, Int, [:index, :checked])
    ))
    for (i, line) in enumerate(lines[3:end])
        if i % 4 == 0
            # Around enters the target through proceed, which has no inbounds context.
            @test line == repr((
                (1, Int, [:checked]),
                (1, Int, [:checked]),
                (6, Int, [:keyword]),
                (6, Int, [:keyword]),
                (1, Int, [:checked]),
                (1, Int, [:index, :checked])
            ))
        else
            @test line == native
        end
    end
end

@testset "Indexed callees keep their type assertions in place" begin
    init = quote
        events = Any[]
        mark(label, value) = (push!(events, label); value)
        expected() = (push!(events, :type); Function)
        f(x) = (push!(events, :f); x)
        functions = Function[f, f]
        struct Runner
            run::Function
        end
        objects = [Runner(f)]
    end
    cases = [
        # Index read, then the type expression, then the assertion, then the call.
        :((functions[1]::expected())(7)),
        :((functions[1]::Int)(7)),
        :((functions[mark(:i, 1)]::mark(:T, Function))(7)),
        :(((functions[1]::Function)::mark(:T, Function))(7)),
        :((functions[mark(:i, 1)]::mark(:T, Function))[mark(:j, 1)](7)),
        # The root's assertion precedes the index read.
        :((functions::mark(:T, Vector))[mark(:i, 1)](7)),
        :((functions::Int)[1](7)),
        # As Julia's lowering, a splatted index is evaluated before the root.
        :((functions::mark(:T, Vector))[mark(:s, (1,))...](7)),
        # Index read, then the assertion, then the field.
        :((objects[mark(:i, 1)]::mark(:T, Runner)).run(7)),
        :((objects[1]::Int).run(7)),
        :(mark(:a, 7) |> (functions[mark(:i, 1)]::mark(:T, Function)))
    ]
    pc = PC(:call_function; pattern = :functions) | PC(:call_function; pattern = :objects)
    record = jp -> :((refs, info) -> push!(events, (:advice, refs)))
    advices = [
        @AdviceBeforeWithArgs(:typed, record),
        @AdviceBeforeWithArgs(:mutable, record),
        @AdviceAround(_ -> :(proceed -> (push!(events, (:advice,)); proceed()))),
        @AdviceAroundWithArgs(
            :typed,
            _ ->
                :((proceed, refs, info) -> (push!(events, (:advice, refs)); proceed()))
        )
    ]
    advised(e) = e isa Tuple && first(e) == :advice
    for (a, advice) in enumerate(advices), body in cases
        # Around cannot select both logical callees of a pipe.
        a >= 3 && Meta.isexpr(body, :call) && body.args[1] == :(|>) && continue
        fixture = (; init, body = Expr(:block, body), observe = :(copy(events)))
        native = run_fixture(fixture)
        woven = run_fixture(
            fixture;
            transform = ex -> complete_call_weave(ex, [Aspect(pc, advice)])
        )
        @test woven.input_unchanged
        @test isequal(native.value, woven.value)
        @test typeof(native.value) === typeof(woven.value)
        @test native.exception_type === woven.exception_type
        @test native.observation == filter(!advised, woven.observation)
        records = filter(advised, woven.observation)
        if !isnothing(native.exception)
            # The assertion or a later step fails before the frame enters Advice.
            @test isempty(records)
        else
            @test length(records) == 1
            # Advice reads the index and field steps; assertions are not references.
            a == 3 || @test all(r -> r.type in (:index, :field), only(records)[2])
        end
    end
end

@testset "Parametric and type-asserted callees keep native evaluation" begin
    init = quote
        events = Any[]
        mark(label, value) = (push!(events, label); value)
        unwrap(r::Ref) = (typeof(r), r[])
        unwrap(v::Vector) = (typeof(v), length(v))
        unwrap(d::Dict) = (typeof(d), sort!(collect(d)))
        unwrap(x) = (typeof(x), x)
        struct KW{T} end
        (::Type{KW{T}})(x; k = 0) where {T} = (push!(events, :call); (T, x, k))
        f(x) = (push!(events, :f); x)
        g(x) = (push!(events, :g); -x)
        functions = Function[f]
        GR = Ref
        GT = Int
    end
    # (body, selected callee text, positional values given to Advice)
    cases = [
        (:(unwrap(Ref{Int}(mark(:a, 7)))), "Ref{Int}", (7,)),
        (:(unwrap(Vector{Int}(undef, mark(:n, 2)))), "Vector{Int}", (undef, 2)),
        # Type arguments are evaluated once, in order, before the value arguments.
        (:(unwrap(Ref{mark(:T, Int)}(mark(:a, 7)))), "Ref{mark(:T, Int)}", (7,)),
        (
            :(unwrap(Dict{mark(:K, Symbol), mark(:V, Int)}(mark(:p, :a => 1)))),
            "Dict{mark(:K, Symbol), mark(:V, Int)}",
            (:a => 1,)
        ),
        # A failing type application throws before the value arguments.
        (:(unwrap(Ref{mark(:T, "s")}(mark(:a, 7)))), "Ref{mark(:T, \"s\")}", nothing),
        (:(
            let R = Ref, T = Int
                unwrap(R{T}(mark(:a, 7)))
            end
        ), "R{T}", (7,)),
        # Rebinding the type names in an argument does not change the callee.
        (:(
            let R = Ref, T = Int
                unwrap(R{T}((R = Vector; T = Float64; mark(:a, 7))))
            end
        ), "R{T}", (7,)),
        (:(
            let R = Ref, T = Int
                read = () -> (R, T)
                unwrap(R{T}((R = Vector; T = Float64; mark(:a, 7))))
            end
        ), "R{T}", (7,)),
        (
            :(unwrap(GR{GT}((global GR = Vector; global GT = Float64; mark(:a, 7))))),
            "GR{GT}",
            (7,)
        ),
        (:(unwrap(Ref{Int}(mark(:s, (7,))...))), "Ref{Int}", (7,)),
        (:(KW{mark(:T, Int)}(mark(:a, 1); k = mark(:k, 2))), "KW{mark(:T, Int)}", (1,)),
        (:(KW{Int}(mark(:a, 1); mark(:kw, (k = 2,))...)), "KW{Int}", (1,)),
        # A type-asserted callee is checked before the value arguments.
        (:((f::mark(:T, Function))(mark(:a, 7))), :f, (7,)),
        (:((f::Int)(mark(:a, 7))), :f, nothing),
        (:((functions[mark(:i, 1)]::mark(:T, Function))(mark(:a, 7))), :functions, (7,)),
        (:(
            let h = f
                (h::Function)((h = g; mark(:a, 7)))
            end
        ), :h, (7,))
    ]
    record = jp -> :((refs, info) -> push!(events, (:advice, Tuple(info.args))))
    # After runs on a failed callee too, without call information.
    after =
        jp -> :(
            (refs, info) ->
                push!(events, (:advice, isnothing(info) ? nothing : Tuple(info.args)))
        )
    advices = [
        @AdviceBeforeWithArgs(:typed, record),
        @AdviceBeforeWithArgs(:mutable, record),
        @AdviceAround(_ -> :(proceed -> (push!(events, (:advice, nothing)); proceed()))),
        @AdviceAroundWithArgs(
            :typed,
            _ -> :(
                (proceed, refs, info) ->
                    (push!(events, (:advice, Tuple(info.args))); proceed())
            )
        ),
        @AdviceAfterWithArgs(:typed, after),
        @AdviceAfterReturningWithArgs(
            :mutable,
            _ -> :((value, refs, info) -> push!(events, (:advice, Tuple(info.args))))
        )
    ]
    advised(e) = e isa Tuple && first(e) == :advice
    for (a, advice) in enumerate(advices), (body, pattern, values) in cases
        pc = PC(:call_function; pattern)
        fixture = (; init, body = Expr(:block, body), observe = :(copy(events)))
        native = run_fixture(fixture)
        woven = run_fixture(
            fixture;
            transform = ex -> complete_call_weave(ex, [Aspect(pc, advice)])
        )
        @test woven.input_unchanged
        @test isequal(native.value, woven.value)
        @test typeof(native.value) === typeof(woven.value)
        @test native.exception_type === woven.exception_type
        @test native.observation == filter(!advised, woven.observation)
        records = filter(advised, woven.observation)
        if isnothing(values)
            # The type application or assertion fails before the frame enters Advice.
            @test !isnothing(native.exception)
            @test records == (a == 5 ? [(:advice, nothing)] : [])
        else
            @test isnothing(native.exception)
            @test length(records) == 1
            a == 3 || @test isequal(only(records)[2], values)
        end
    end
    # As other computed callees evaluated before the arguments, they are allowed in
    # fragments.
    for (body, pattern) in (
        (:(Ref{Int}(identity(7))[]), "Ref{Int}"),
        (:((identity::Function)(identity(7))), :identity)
    )
        quiet = @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> 0))
        output = public_weave(body, [Aspect(PC(:call_function; pattern), quiet)])
        @test Core.eval(Module(gensym(:Fragment)), output) == 7
    end
    # Other computed callees still need a scope proof.
    @test_throws "unsupported callee syntax" complete_call_weave(
        :((x -> x)(identity(1))),
        [Aspect(PC(:call_function), @AdviceBeforeWithArgs(:typed, record))]
    )
end

@testset "Inline keywords and parenthesized assignments keep their call syntax" begin
    # `f(a = 1)` writes keywords without `;`, and `(w = 4)` is a positional
    # assignment. Julia 1.10 frames such calls after evaluating their operands, and
    # the tuple of the operands must not read them as named elements.
    fixture(body) = (
        init = quote
            events = Any[]
            f(args...; kwargs...) =
                (push!(events, (:f, args, (; kwargs...))); length(args))
            r(g; n = 1) = g(n)
        end,
        body = Expr(:block, body),
        observe = :(copy(events))
    )
    withargs = @AdviceBeforeWithArgs(
        :typed,
        jp -> :((refs, info) -> push!(events, (:advice, info.args, info.kargs)))
    )
    around = @AdviceAround(jp -> :(proceed -> proceed()))
    cases = [
        (:f, :(f(a = 3)), 0, (:advice, (), (; a = 3)), (:f, (), (; a = 3))),
        (:f, :(f(1, c = 2)), 1, (:advice, (1,), (; c = 2)), (:f, (1,), (; c = 2))),
        (:f, :(f(1, c = 2::Int)), 1, (:advice, (1,), (; c = 2)), (:f, (1,), (; c = 2))),
        (:r, :(r(n = 3) do i
            i * 2
        end), 6, nothing, nothing),
        (:+, :((w = 4) + 1), 5, (:advice, (4, 1), (;)), nothing)
    ]
    for (name, body, value, advised, called) in cases, advice in (withargs, around)
        result = run_fixture(
            fixture(body);
            transform = ex ->
                complete_call_weave(ex, [Aspect(@PointcutCallFunction(name), advice)])
        )
        @test result.exception === nothing
        @test result.value == value
        expected = Any[]
        advice === withargs && !isnothing(advised) && push!(expected, advised)
        isnothing(called) || push!(expected, called)
        isnothing(advised) && isnothing(called) || @test result.observation == expected
    end
end

@testset "Keyword pairs and field callees of keyword calls reject Advice" begin
    # A wrapped `=>` is no longer a keyword, and a wrapped field callee is read before
    # the arguments where Julia reads it after them.
    init = quote
        events = Any[]
        f(x; kwargs...) = (x, (; kwargs...))
        mutable struct Holder
            fn::Any
        end
        g(x; k = 0) = (:g, x, k)
        h(x; k = 0) = (:h, x, k)
    end
    before = @AdviceBefore(jp -> :(() -> push!(events, :advice)))
    cases = [
        (:(f(1; :a => 2)), [Aspect(@PointcutCallFunction(:(=>)), before)], (1, (; a = 2))),
        (
            quote
                s = Holder(g)
                s.fn(1; k = (s = Holder(h); 2))
            end,
            [Aspect(PC(:reference_struct; pattern = :s), before)],
            (:h, 1, 2)
        )
    ]
    for (body, aspects, value) in cases
        fixture = (; init, body = Expr(:block, body), observe = :(copy(events)))
        # Strict mode rejects the position; the message names the remedy.
        err = try
            complete_call_weave(deepcopy(fixture.body), aspects)
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError && occursin("unsupported", err.msg)
        # Lenient mode keeps the code as written and records the rejection.
        records = WeaveDiagnostic[]
        result = run_fixture(
            fixture;
            transform = ex -> weave(
                ex,
                aspects;
                call_scope = :complete,
                strict = false,
                diagnostics = records
            )
        )
        @test result.exception === nothing
        @test result.value == value
        @test result.observation == []
        @test any(r -> r.kind === :unsupported, records)
    end
end

@testset "Broadcast keyword calls reject Advice on their field callee" begin
    # `s.fn.(xs; k = v)` reads the callee after the keyword arguments, as `s.fn(xs; k = v)` does.
    ex = quote
        struct Holder
            fn
        end
        g(x; k) = (:g, x, k)
        h(x; k) = (:h, x, k)
        s = Holder(g)
        s.fn.([1]; k = (s = Holder(h); 2))
    end
    aspects =
        [Aspect(PC(:reference_struct; pattern = :s), @AdviceBefore(jp -> :(() -> nothing)))]
    @test_throws ArgumentError weave(ex, aspects; call_scope = :complete)
    records = WeaveDiagnostic[]
    woven =
        weave(ex, aspects; call_scope = :complete, strict = false, diagnostics = records)
    @test any(d -> d.kind == :unsupported, records)
    @test Core.eval(Module(gensym(:BroadcastCallee)), woven) == [(:h, 1, 2)]
end

@testset "Dynamic guard frames preserve inbounds propagation" begin
    # Pkg.test forces bounds checks, so observe propagation in an auto-mode child.
    code = raw"""
    using AspectWeaver, Test
    function check_case(kind, condition, advice_kind, mode; depth = 1)
        m = Module()
        source = quote
            const EVENTS = Symbol[]
            gate(info) = info.args[1]
            Base.@propagate_inbounds function checked(flag)
                @boundscheck push!(EVENTS, :checked)
                7
            end
            unchecked(flag) = @inbounds checked(flag)
            ordinary(flag) = checked(flag)
            entry(flag) = unchecked(flag)
        end
        pc = PC(kind; pattern = :checked)
        isnothing(condition) || (pc &= condition)
        advice = if advice_kind == :before
            mode == :typed ?
                @AdviceBeforeWithArgs(:typed, jp -> :((args...) -> nothing)) :
                @AdviceBeforeWithArgs(:mutable, jp -> :((args...) -> nothing))
        elseif advice_kind == :after
            mode == :typed ?
                @AdviceAfterWithArgs(:typed, jp -> :((args...) -> nothing)) :
                @AdviceAfterWithArgs(:mutable, jp -> :((args...) -> nothing))
        elseif advice_kind == :returning
            mode == :typed ?
                @AdviceAfterReturningWithArgs(:typed, jp -> :((value, args...) -> nothing)) :
                @AdviceAfterReturningWithArgs(:mutable, jp -> :((value, args...) -> nothing))
        else
            mode == :typed ?
                @AdviceAroundWithArgs(:typed, jp -> :((proceed, args...) -> proceed())) :
                @AdviceAroundWithArgs(:mutable, jp -> :((proceed, args...) -> proceed()))
        end
        aspects = [Aspect(pc, advice) for _ in 1:depth]
        Core.eval(m, weave(macroexpand(m, source), aspects; call_scope = :complete))
        events = Base.invokelatest(getfield, m, :EVENTS)
        for name in (:entry, :unchecked, :ordinary), flag in (false, true)
            empty!(events)
            value = Base.invokelatest(Base.invokelatest(getfield, m, name), flag)
            applies = isnothing(condition) ||
                condition == RuntimeArgs(:Bool) ||
                (condition == RuntimeIf(:gate) && flag) ||
                (condition isa CFlow && name == :entry)
            expected = name == :ordinary || (advice_kind == :around && applies) ?
                [:checked] : Symbol[]
            @test value === 7
            @test events == expected
        end
    end
    @testset "guard propagation" begin
        @test Base.JLOptions().check_bounds == 0
        for kind in (:call_function, :execution_function),
            condition in (nothing, RuntimeIf(:gate), RuntimeArgs(:Bool),
                          RuntimeArgs(:String), CFlow(PC(:execution_function; pattern = :entry))),
            advice in (:before, :after, :returning, :around), mode in (:typed, :mutable)
            check_case(kind, condition, advice, mode)
        end
        for kind in (:call_function, :execution_function),
            advice in (:before, :after, :returning, :around),
            mode in (:typed, :mutable), depth in (2, 4, 16)
            check_case(kind, RuntimeIf(:gate), advice, mode; depth)
        end
    end
    """
    project = dirname(Base.active_project())
    command = `$(Base.julia_cmd()) --startup-file=no --check-bounds=auto --project=$project -e $code`
    @test occursin("guard propagation", child_stdout(command))
end

@testset "Frames reject qualified lowering-only callees" begin
    for ex in (
        :(Base.llvmcall("ret i64 1", Int64, Tuple{})),
        :(Core.Intrinsics.llvmcall("ret i64 1", Int64, Tuple{})),
        Expr(:call, GlobalRef(Base, :llvmcall), "ret i64 1", :Int64, :(Tuple{})),
        Expr(:call, GlobalRef(Core.Intrinsics, :cglobal), :(:x))
    )
        @test_throws ArgumentError AspectWeaver.Weaving.call_parts(ex)
    end
    code = quote
        one() = Base.llvmcall("ret i64 1", Int64, Tuple{})
    end
    selection = PC(:call_function)
    for advice in (
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> nothing)),
        @AdviceAround(_ -> :(p -> p()))
    )
        error = try
            complete_call_weave(code, [Aspect(selection, advice)])
            nothing
        catch e
            e
        end
        @test error isa ArgumentError
        @test occursin("llvmcall", sprint(showerror, error))
        diagnostics = WeaveDiagnostic[]
        skipped = with_logger(NullLogger()) do
            weave(
                code,
                [Aspect(selection, advice)];
                strict = false,
                diagnostics,
                call_scope = :complete
            )
        end
        @test occursin(
            "llvmcall",
            only(filter(d -> d.kind == :unsupported, diagnostics)).message
        )
        scope = Module(gensym(:Llvmcall))
        Core.eval(scope, skipped)
        @test Core.eval(scope, :(one())) === 1
    end
    plain = @AdviceBefore(jp -> :(() -> nothing))
    scope = Module(gensym(:Llvmcall))
    Core.eval(scope, complete_call_weave(code, [Aspect(selection, plain)]))
    @test Core.eval(scope, :(one())) === 1

    user = quote
        module Builder
        llvmcall(x) = x + 1
        end
        Builder.llvmcall(1)
    end
    frame = @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> nothing))
    woven = complete_call_weave(user, [Aspect(PC(:call_function), frame)])
    @test Core.eval(Module(gensym(:Builder)), woven) == 2
end

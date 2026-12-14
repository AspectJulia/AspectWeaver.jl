plain_diff_value(::Union{Nothing, Bool, Int, String}) = true
plain_diff_value(value::NamedTuple) = all(plain_diff_value, values(value))
plain_diff_value(value::AbstractVector) = all(plain_diff_value, value)
plain_diff_value(_) = false

diff_trace(pc; name = :trace) = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)); name)

@testset "Identical previews give an empty diff" begin
    input = Meta.parseall("identity(1)\nf(identity(2))"; filename = "diff-same.jl")
    aspect = diff_trace(PC(:call_function; pattern = :identity))
    for detail in (:full, :summary)
        preview = preview_weave(input, [aspect]; detail)
        for result in
            (diff_previews(preview, preview), diff_previews(preview, deepcopy(preview)))
            @test plain_diff_value(result)
            @test !result.changed
            @test result.summary == (selected_count = 0, applied_count = 0, issue_count = 0)
            @test isempty(result.aspects)
            @test isempty(result.new_diagnostics) && isempty(result.resolved_diagnostics)
            @test result.locations_compared == (detail === :full)
        end
    end
    full = diff_previews(preview_weave(input, [aspect]), preview_weave(input, [aspect]))
    @test !full.changed
    @test isempty(full.newly_selected) && isempty(full.no_longer_selected)
    @test isempty(full.unmatched)
end

@testset "Selection changes are reported per registration and location" begin
    old_input = Meta.parseall("identity(1)\nf(2)"; filename = "diff-app.jl")
    new_input = Meta.parseall("identity(1)\nidentity(2)"; filename = "diff-app.jl")
    traced = diff_trace(PC(:call_function; pattern = :identity))
    other = diff_trace(PC(:call_function; pattern = :f); name = :other)
    old = preview_weave(old_input, [traced, other])
    new = preview_weave(new_input, [traced, other])
    result = diff_previews(old, new)
    @test plain_diff_value(result)
    @test result.changed
    @test result.summary == (selected_count = 0, applied_count = 0, issue_count = 0)
    @test [row.registration_index for row in result.aspects] == [1, 2]
    gained, lost = result.aspects
    @test gained.selected == (old = 1, new = 2, delta = 1)
    @test gained.applied == (old = 1, new = 2, delta = 1)
    @test lost.selected == (old = 1, new = 0, delta = -1)
    added = only(result.newly_selected)
    @test added == (
        registration_index = 1,
        kind = "call",
        file = "diff-app.jl",
        line = 2,
        position = [4]
    )
    removed = only(result.no_longer_selected)
    @test removed.registration_index == 2 && removed.line == 2
    @test isempty(result.unmatched)
    reverse = diff_previews(new, old)
    @test reverse.newly_selected == result.no_longer_selected
    @test reverse.no_longer_selected == result.newly_selected

    # Occurrence IDs are local; equal IDs at different places are not one location.
    moved =
        preview_weave(Meta.parseall("\nidentity(1)"; filename = "diff-app.jl"), [traced])
    first = preview_weave(Meta.parseall("identity(1)"; filename = "diff-app.jl"), [traced])
    @test only(only(moved.selections).occurrences).id ==
          only(only(first.selections).occurrences).id
    shift = diff_previews(first, moved)
    @test isempty(shift.aspects)
    @test only(shift.newly_selected).line == 2
    @test only(shift.no_longer_selected).line == 1

    # Aspects match by registration index, not by their position in the vector.
    snapshot = inspect_aspects([traced, other])
    subset = filter_aspects(a -> a.name == :other, snapshot)
    narrowed =
        diff_previews(preview_weave(old_input, snapshot), preview_weave(old_input, subset))
    row = only(narrowed.aspects)
    @test row.registration_index == 1
    @test row.new_aspect_index === nothing
    @test row.selected == (old = 1, new = 0, delta = -1)
    @test only(narrowed.no_longer_selected).registration_index == 1
    @test isempty(narrowed.newly_selected)
end

@testset "Diagnostics appear and resolve" begin
    aspect = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBeforeWithArgs(jp -> :((refs, args) -> $(nothing)))
    )
    clean = preview_weave(
        Meta.parseall("identity(3)"; filename = "diff-issue.jl"),
        [aspect];
        strict = false
    )
    broken = preview_weave(
        Meta.parseall("identity.([1,2])\nidentity(3)"; filename = "diff-issue.jl"),
        [aspect];
        strict = false
    )
    appeared = diff_previews(clean, broken)
    @test plain_diff_value(appeared)
    @test appeared.summary.issue_count == 1
    issue = only(appeared.new_diagnostics)
    @test issue.code == "unsupported"
    @test issue.registration_index == 1
    @test only(issue.locations).file == "diff-issue.jl"
    @test issue.exception_type == "ArgumentError"
    @test isempty(appeared.resolved_diagnostics)
    @test only(appeared.aspects).issues == (old = 0, new = 1, delta = 1)
    resolved = diff_previews(broken, clean)
    @test only(resolved.resolved_diagnostics) == issue
    @test isempty(resolved.new_diagnostics)
end

@testset "Shared positions with different counts are unmatched" begin
    aspect = diff_trace(@PointcutXPath("//call"))
    piped =
        preview_weave(Meta.parseall("1 |> identity"; filename = "diff-pipe.jl"), [aspect])
    called =
        preview_weave(Meta.parseall("identity(1)"; filename = "diff-pipe.jl"), [aspect])
    result = diff_previews(piped, called)
    @test result.changed
    @test isempty(result.newly_selected) && isempty(result.no_longer_selected)
    @test only(result.unmatched) == (
        registration_index = 1,
        kind = "call",
        file = "diff-pipe.jl",
        line = 1,
        position = [2],
        old_count = 2,
        new_count = 1
    )
    @test !diff_previews(piped, piped).changed
end

@testset "Reduced previews compare counts and diagnostics only" begin
    aspect = diff_trace(PC(:call_function; pattern = :identity))
    old_input = Meta.parseall("identity(1)\nf(2)"; filename = "diff-reduced.jl")
    new_input = Meta.parseall("identity(1)\nidentity(2)"; filename = "diff-reduced.jl")
    full = preview_weave(old_input, [aspect])
    counts = preview_weave(new_input, [aspect]; detail = :summary)
    for result in (diff_previews(full, counts), diff_previews(counts, full))
        @test plain_diff_value(result)
        @test !result.locations_compared
        @test result.newly_selected === nothing
        @test result.no_longer_selected === nothing
        @test result.unmatched === nothing
        @test abs(only(result.aspects).selected.delta) == 1
    end
    @test diff_previews(full, counts).old_detail == "full"
    @test diff_previews(full, counts).new_detail == "summary"
    generated = preview_weave(new_input, [aspect]; detail = :generated)
    @test_throws ArgumentError diff_previews(full, generated)
    @test_throws ArgumentError diff_previews(generated, counts)
end

compare_before(pattern, body) =
    Aspect(PC(:call_function; pattern), @AdviceBefore(jp -> :(() -> $body)))

@testset "Native and woven runs compare chosen observations" begin
    code = quote
        f(x) = (push!(log, :f); x + 1)
        f(1)
    end
    tracing = compare_before(:f, :(push!(log, :advice)))
    result = compare_woven(code, [tracing]; setup = :(log = Symbol[]), events = :log)
    @test result isa BehaviorComparison
    @test [o.name for o in result.observations] == [:value, :value_type, :exception, :events]
    @test !result.matched
    @test all(o -> o.matched, result.observations[1:3])
    @test result[:value].native == result[:value].woven == 2
    @test result[:value_type].woven === Int
    @test result[:exception].native === result[:exception].woven === nothing
    events = result[:events]
    @test !events.matched
    @test events.native == [:f] && events.woven == [:advice, :f]
    @test_throws KeyError result[:counts]
    @test result.native.scope !== result.woven.scope
    @test result.native.state !== result.woven.state
    @test result.woven.events == [:advice, :f]
    @test result.woven_code isa Expr

    for intentional in ((:advice,), ==(:advice))
        quiet = compare_woven(
            code,
            [tracing];
            setup = :(log = Symbol[]),
            events = (scope, _) -> scope.log,
            intentional_events = intentional
        )
        @test quiet.matched
        @test quiet[:events].woven == [:f]
        @test quiet.woven.events == [:advice, :f]
    end
    @test assert_woven_matches(
        code,
        [tracing];
        setup = :(log = Symbol[]),
        events = :log,
        intentional_events = (:advice,)
    ).matched
    selected = compare_woven(
        code,
        [tracing];
        setup = :(log = Symbol[]),
        events = :log,
        compare = (:value,)
    )
    @test selected.matched && only(selected.observations).name === :value

    text = sprint(show, MIME"text/plain"(), result)
    @test occursin("1 of 4 observations differ", text)
    @test occursin("MISMATCH events", text)
    err = try
        assert_woven_matches(code, [tracing]; setup = :(log = Symbol[]), events = :log)
        nothing
    catch caught
        caught
    end
    @test err isa BehaviorMismatchError
    @test !err.comparison.matched
    @test occursin("woven:  [:advice, :f]", sprint(showerror, err))
end

@testset "Woven runs report each kind of mismatch" begin
    marked = quote
        mark() = nothing
        mark()
        box[]
    end
    retype = compare_before(:mark, :(box[] = 2.0))
    result = compare_woven(marked, [retype]; setup = :(box = Ref{Any}(1)))
    @test !result[:value].matched && !result[:value_type].matched
    @test result[:value_type].native === Int && result[:value_type].woven === Float64
    @test result[:exception].matched

    observed = compare_woven(
        quote
            mark() = nothing
            mark()
            nothing
        end,
        [compare_before(:mark, :(box[] = 3))];
        setup = :(box = Ref(1)),
        observe = (_, state) -> state[]
    )
    @test [o.name for o in observed.observations] == [:value, :value_type, :exception, :observation]
    @test !observed.matched && observed[:value].matched
    @test (observed[:observation].native, observed[:observation].woven) == (1, 3)

    swapped = compare_woven(
        quote
            mark() = nothing
            mark()
            pick[]
        end,
        [compare_before(:mark, :(pick[] = objects.b))];
        setup = quote
            objects = (a = [1], b = [1])
            pick = Ref{Any}(objects.a)
            objects
        end,
        identity = (_, state) -> (state.a, state.b)
    )
    @test swapped[:value].matched
    @test !swapped[:identity].matched
    @test (swapped[:identity].native, swapped[:identity].woven) == ([1], [2])

    recounted = compare_woven(
        quote
            f() = (hits[] += 1; 1)
            f()
        end,
        [compare_before(:f, :(hits[] += 10))];
        setup = :(hits = Ref(0)),
        counts = :(hits[])
    )
    @test recounted[:value].matched && !recounted[:counts].matched
    @test (recounted[:counts].native, recounted[:counts].woven) == (1, 11)

    defined = quote
        g(x) = (mark(); x * box[])
        mark() = nothing
    end
    called = compare_woven(
        defined,
        [compare_before(:mark, :(box[] = 5))];
        setup = scope -> Core.eval(scope, :(box = Ref(1))),
        run = (scope, _) -> scope.g(2)
    )
    @test (called[:value].native, called[:value].woven) == (2, 10)
    @test compare_woven(defined, Aspect[]; setup = :(box = Ref(1)), run = :(g(3))).matched

    @test_throws ArgumentError compare_woven(marked, Aspect[]; compare = (:missing,))
    @test_throws ArgumentError compare_woven(marked, Aspect[]; compare = (:events,))
    @test_throws ArgumentError compare_woven(marked, Aspect[]; compare = (:observation,))
    @test_throws ArgumentError compare_woven(marked, Aspect[]; compare = (:value, :value))
end

@testset "Woven runs compare exceptions by type and optionally message" begin
    code = quote
        mark() = nothing
        mark()
        1
    end
    raising = compare_before(:mark, :(error("advice")))
    result = compare_woven(code, [raising])
    @test !result.matched
    @test result[:exception].native === nothing
    @test result[:exception].woven === ErrorException
    @test result.woven.exception == ErrorException("advice")
    @test result[:value].woven === nothing && result[:value_type].woven === nothing

    both = quote
        mark() = nothing
        mark()
        error("native")
    end
    same_type = compare_woven(both, [raising]; setup = :(log = Symbol[]), events = :log)
    @test same_type.matched
    messages = compare_woven(both, [raising]; exception_message = true)
    @test !messages.matched
    @test messages[:exception].native == (ErrorException, "native")
    @test messages[:exception].woven == (ErrorException, "advice")
    @test compare_woven(both, Aspect[]; exception_message = true).matched

    # Setup failures are harness errors, not observed exceptions.
    @test_throws ErrorException compare_woven(code, Aspect[]; setup = :(error("setup")))
end

@testset "Compared types are read from each run's module" begin
    # Each run defines the types of `code` anew, so they are compared by name.
    definitions = [
        :(struct Marker <: Exception
            code::Int
        end),
        :(module Inner
        struct Box{T}
            value::T
        end
        end),
        :(f(x) = x > 1 ? throw(Marker(x)) : Inner.Box(x))
    ]
    code(value) = Expr(:toplevel, definitions..., :(f($value)))
    returning = compare_woven(code(1), Aspect[]; compare = (:value_type,))
    @test returning.matched
    @test returning[:value_type].native !== returning[:value_type].woven
    throwing = compare_woven(
        code(2),
        Aspect[];
        compare = (:value, :exception),
        exception_message = true
    )
    @test throwing.matched
    @test throwing[:exception].native[1] !== throwing[:exception].woven[1]
    # A different type still differs.
    replaced = Aspect(
        PC(:call_function; pattern = :f),
        @AdviceAround(jp -> :(_ -> $(GlobalRef(Base, :nothing))))
    )
    @test !compare_woven(code(1), [replaced]; compare = (:value_type,)).matched
end

@testset "The original code runs as top-level statements with an include" begin
    # A block runs as `weave` emits its output, so modules, macros defined in the
    # same code and a literal include behave in both runs.
    module_code = quote
        module Inner
        f() = 1
        end
        Inner.f()
    end
    @test compare_woven(module_code, Aspect[]).matched
    macro_code = quote
        macro twice(ex)
            :(2 * $(esc(ex)))
        end
        @twice 3
    end
    @test compare_woven(macro_code, Aspect[]).matched
    mktempdir() do dir
        write(joinpath(dir, "leaf.jl"), "leaf() = 4\n")
        include_code = Expr(:block, :(include($(joinpath(dir, "leaf.jl")))), :(leaf()))
        result = compare_woven(include_code, Aspect[]; compare = (:value, :exception))
        @test result.matched
        @test result[:value].native == 4
    end
end

@testset "Compared types ignore the numbering of closure types" begin
    code = quote
        work(x) = x
        work(1)
        (i + 1 for i = 1:3)
    end
    tracing = Aspect(@PointcutCallFunction(:work), @AdviceBefore(jp -> :(() -> nothing)))
    result = compare_woven(code, [tracing]; compare = (:value_type,))
    @test result.matched
    @test occursin("Generator", string(result[:value_type].native))
    returning = quote
        make() = () -> 1
        make()
    end
    @test compare_woven(returning, [tracing]; compare = (:value_type,)).matched
end

@testset "Only closure type numbers are ignored in compared types" begin
    code = quote
        k = 1
        f() = Val(Symbol("#", k))
        f()
    end
    replaced = Aspect(
        PC(:call_function; pattern = :f),
        @AdviceAround(jp -> :(_ -> $(Val(Symbol("#2")))))
    )
    @test !compare_woven(code, [replaced]; compare = (:value_type,)).matched
    ticket = quote
        k = 1
        g() = error("ticket #", k)
        g()
    end
    renumbered = Aspect(
        PC(:call_function; pattern = :g),
        @AdviceAround(jp -> :(_ -> $(GlobalRef(Base, :error))("ticket #2")))
    )
    result = compare_woven(
        ticket,
        [renumbered];
        compare = (:exception,),
        exception_message = true
    )
    @test !result.matched
end

@testset "Closure numbers in error messages are ignored" begin
    # Without line nodes both runs report the closure's method at `none:0`.
    code = Base.remove_linenums!(:(
        begin
            g(1)
            z = (() -> 1)
            z(2)
        end
    ))
    tracing = Aspect(@PointcutCallFunction(:g), @AdviceBefore(jp -> :(() -> nothing)))
    result = compare_woven(
        code,
        [tracing];
        setup = :(g(x) = x),
        compare = (:exception,),
        exception_message = true
    )
    @test result.matched
    @test result[:exception].native[1] === MethodError
end

@testset "Compared types retain digits in source names" begin
    # Low numeric names collide with Julia's keyword-closure types and can add
    # methods to DataType itself. Keep the numeric shape without sharing a counter.
    for (first_name, second_name) in (
        (Symbol("#Box1"), Symbol("#Box2")),
        (Symbol("#1000001#1000002"), Symbol("#1000003#1000004"))
    )
        code = quote
            struct $first_name end
            struct $second_name end
            f() = $first_name()
            f()
        end
        replacement = Aspect(
            PC(:call_function; pattern = :f),
            @AdviceAround(jp -> :(_ -> $second_name()))
        )
        options = (compare = (:value_type,), weave_options = (call_scope = :complete,))
        @test compare_woven(code, Aspect[]; options...).matched
        result = compare_woven(code, [replacement]; options...)
        @test !result.matched
        @test !result[:value_type].matched
        @test_throws BehaviorMismatchError assert_woven_matches(
            code,
            [replacement];
            options...
        )
    end
end

@testset "Compared closures retain digits in their enclosing function names" begin
    code = quote
        f1() = () -> 1
        f2() = () -> 2
        f1()
    end
    replacement =
        Aspect(PC(:call_function; pattern = :f1), @AdviceAround(jp -> :(_ -> f2())))
    options = (compare = (:value_type,), weave_options = (call_scope = :complete,))
    @test compare_woven(code, Aspect[]; options...).matched
    @test !compare_woven(code, [replacement]; options...).matched
end

@testset "Literal exception text retains hash-prefixed numbers" begin
    for (native_message, woven_message) in (
        ("ticket `#item1`", "ticket `#item2`"),
        ("token `#1#2`", "token `#3#4`"),
        ("literal var\"#1#2\"", "literal var\"#3#4\"")
    )
        code = quote
            f() = error($native_message)
            f()
        end
        replacement = Aspect(
            PC(:call_function; pattern = :f),
            @AdviceAround(jp -> :(_ -> $(GlobalRef(Base, :error))($woven_message)))
        )
        options = (compare = (:exception,), exception_message = true)
        @test compare_woven(code, Aspect[]; options...).matched
        result = compare_woven(code, [replacement]; options...)
        @test !result.matched
        @test result[:exception].native == (ErrorException, native_message)
        @test result[:exception].woven == (ErrorException, woven_message)
    end
end

module ComparedHashTypes
struct var"#Box#1" end
struct var"#Box#2" end
struct var"#Param#1"{T} end
struct var"#Param#2"{T} end
end

@testset "Compared types preserve names in interpolated external values" begin
    first_type, second_type = ComparedHashTypes.var"#Box#1", ComparedHashTypes.var"#Box#2"
    for (first_ref, second_ref) in (
        (first_type, second_type),
        (
            GlobalRef(ComparedHashTypes, Symbol("#Box#1")),
            GlobalRef(ComparedHashTypes, Symbol("#Box#2"))
        ),
        (ComparedHashTypes.var"#Param#1"{Int}, ComparedHashTypes.var"#Param#2"{Int}),
        (Tuple{first_type}, Tuple{second_type})
    )
        first_expr =
            first_ref isa Type && first_ref <: Tuple ?
            Expr(:tuple, Expr(:call, first_type)) : Expr(:call, first_ref)
        second_expr =
            second_ref isa Type && second_ref <: Tuple ?
            Expr(:tuple, Expr(:call, second_type)) : Expr(:call, second_ref)
        code = Expr(:block, :(f() = $first_expr), :(f()))
        replacement = Aspect(
            PC(:call_function; pattern = :f),
            @AdviceAround(jp -> :(_ -> $second_expr))
        )
        @test compare_woven(code, Aspect[]; compare = (:value_type,)).matched
        @test !compare_woven(code, [replacement]; compare = (:value_type,)).matched
    end
    names = AspectWeaver.Tools.comparison_source_names!(
        Set{String}(),
        ComparedHashTypes.var"#Param#1"
    )
    @test "var\"#Param#1\"" in names
    union_names = AspectWeaver.Tools.comparison_source_names!(
        Set{String}(),
        Union{first_type, second_type}
    )
    @test "var\"#Box#1\"" in union_names && "var\"#Box#2\"" in union_names
end

module ComparedFactoryTypes
struct var"#Failure#1" <: Exception end
struct var"#Failure#2" <: Exception end
struct var"#Box#1" end
struct var"#Box#2" end
struct var"#Param#1"{T} end
fail_native() = throw(var"#Failure#1"())
fail_woven() = throw(var"#Failure#2"())
box_native() = var"#Box#1"()
box_woven() = var"#Box#2"()
pair_native() = (var"#Box#1"(), var"#Box#2"())
pair_woven() = (var"#Box#2"(), var"#Box#1"())
param_native() = var"#Param#1"{var"#Box#1"}()
param_woven() = var"#Param#1"{var"#Box#2"}()
vector_native() = var"#Box#1"[]
vector_woven() = var"#Box#2"[]
end

@testset "Compared types keep names of types that only a factory returns" begin
    replaced(native, woven) = (
        :(const factory = $(GlobalRef(ComparedFactoryTypes, native))),
        Aspect(
            PC(:call_function; pattern = :factory),
            @AdviceAround(_ -> :(_ -> $(GlobalRef(ComparedFactoryTypes, woven))()))
        )
    )
    weave_options = (; call_scope = :complete)

    setup, aspect = replaced(:fail_native, :fail_woven)
    options = (; setup, weave_options)
    @test compare_woven(:(factory()), Aspect[]; options...).matched
    result = compare_woven(:(factory()), [aspect]; options...)
    @test result[:exception].native === ComparedFactoryTypes.var"#Failure#1"
    @test result[:exception].woven === ComparedFactoryTypes.var"#Failure#2"
    @test !result[:exception].matched
    @test !result.matched
    @test_throws BehaviorMismatchError assert_woven_matches(
        :(factory()),
        [aspect];
        options...
    )

    for (native, woven) in (
        (:box_native, :box_woven),
        (:pair_native, :pair_woven),
        (:param_native, :param_woven),
        (:vector_native, :vector_woven)
    )
        setup, aspect = replaced(native, woven)
        options = (; setup, weave_options, compare = (:value_type,))
        @test compare_woven(:(factory()), Aspect[]; options...).matched
        @test !compare_woven(:(factory()), [aspect]; options...).matched
    end

    # The value reaches the run only through a `run` hook, so no AST names its type.
    run_setup, run_aspect = replaced(:box_native, :box_woven)
    run_options =
        (; setup = run_setup, weave_options, run = :(value()), compare = (:value_type,))
    code = :(value() = factory())
    @test compare_woven(code, Aspect[]; run_options...).matched
    @test !compare_woven(code, [run_aspect]; run_options...).matched
end

@testset "Compared closures still ignore numbering next to external factory types" begin
    setup = :(const factory = $(GlobalRef(ComparedFactoryTypes, :box_native)))
    code = :(pair() = (factory(), x -> x + 1); pair())
    advice =
        Aspect(PC(:call_function; pattern = :factory), @AdviceBefore(_ -> :(() -> nothing)))
    @test compare_woven(
        code,
        [advice];
        setup,
        weave_options = (; call_scope = :complete),
        compare = (:value_type,)
    ).matched
end

@testset "Comparison distinguishes thrown nothing from successful nothing" begin
    throwing = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBefore(_ -> :(() -> throw(nothing)))
    )
    identity_calls = Ref(0)
    result = compare_woven(
        :(identity(nothing)),
        [throwing];
        identity = (_, _) -> (identity_calls[] += 1; [nothing])
    )
    @test !result.matched
    @test !result[:value_type].matched
    @test !result[:exception].matched
    @test result[:exception].native === nothing
    @test result[:exception].woven === Nothing
    @test result.native.threw === false
    @test result.woven.threw === true
    @test result.woven.exception === nothing
    @test result.native.identity == [1]
    @test result.woven.identity === nothing
    @test identity_calls[] == 1
    @test_throws BehaviorMismatchError assert_woven_matches(
        :(identity(nothing)),
        [throwing]
    )
    for code in (:(throw(nothing)), :(
        begin
            nothing
        end
    ))
        @test compare_woven(code, Aspect[]; exception_message = true).matched
    end
    run_failure = compare_woven(:(
        begin
            1
        end
    ), Aspect[]; run = :(throw(nothing)))
    @test run_failure.matched
    @test run_failure.native.threw && run_failure.woven.threw
    @test run_failure[:value_type].native === nothing
    fixture = (; init = :(nothing), body = :(throw(nothing)), observe = :(nothing))
    failed = run_fixture(fixture)
    successful = run_fixture(merge(fixture, (; body = :(nothing))))
    @test failed.threw && !successful.threw
    @test failed.exception_type === Nothing
    @test successful.exception_type === nothing
end

@testset "Comparison observes methods defined during execution" begin
    source = quote
        const message = Ref("native")
        struct LocalFailure <: Exception end
        Base.showerror(io::IO, ::LocalFailure) = print(io, message[])
        fail() = throw(LocalFailure())
        fail()
    end
    advice = Aspect(
        PC(:call_function; pattern = :fail),
        @AdviceBefore(_ -> :(() -> (message[] = "woven")))
    )
    comparison =
        compare_woven(source, [advice]; compare = (:exception,), exception_message = true)
    @test !comparison.matched
    @test comparison[:exception].native[2] == "native"
    @test comparison[:exception].woven[2] == "woven"

    iterable = quote
        struct LocalEvents
            items::Vector{Any}
        end
        Base.length(x::LocalEvents) = length(x.items)
        Base.iterate(x::LocalEvents, state = 1) = iterate(x.items, state)
        value = Ref(1)
        value
    end
    comparison = compare_woven(
        iterable,
        Aspect[];
        events = :(LocalEvents(Any[:one])),
        identity = :(LocalEvents(Any[value])),
        compare = (:events, :identity)
    )
    @test comparison.matched
    @test comparison.native.events == [:one]
    @test comparison.native.identity == [1]

    equal = quote
        struct LocalValue
            x::Int
        end
        Base.isequal(a::LocalValue, b) = hasproperty(b, :x) && a.x == b.x
        LocalValue(1)
    end
    @test compare_woven(equal, Aspect[]; compare = (:value,)).matched
end

@testset "Behavior comparison treats shaped events as iteration sequences" begin
    source = :(identity(7))
    values = (
        [1, 2, 3, 4],
        (1, 2, 3, 4),
        [1 2; 3 4],
        fill(7),
        Matrix{Int}(undef, 0, 3),
        reshape(1:8, 2, 2, 2)
    )
    for value in values, shaped_generator in (false, true)
        count = Ref(0)
        events = (_, _) -> shaped_generator ? ((count[] += 1; x) for x in value) : value
        result = compare_woven(source, Aspect[]; events, compare = (:events,))
        @test result.matched
        @test result[:events].native == vec(collect(value))
        @test result[:events].woven == vec(collect(value))
        @test result[:events].native isa AbstractVector
        @test !shaped_generator || count[] == 2 * length(value)
        @test assert_woven_matches(source, Aspect[]; events, compare = (:events,)).matched
    end
    runs = Ref(0)
    setup = _ -> (runs[] += 1)
    events =
        (_, run) -> run == 1 ? reshape([:native], 1, 1) : reshape([:native, :advice], 1, 2)
    result = compare_woven(
        source,
        Aspect[];
        setup,
        events,
        intentional_events = (:advice,),
        compare = (:events,)
    )
    @test result.matched
    runs[] = 0
    events =
        (_, run) -> run == 1 ? reshape([:advice], 1, 1) : reshape([:native, :advice], 1, 2)
    result = compare_woven(
        source,
        Aspect[];
        setup,
        events,
        intentional_events = (:advice,),
        compare = (:events,)
    )
    @test !result.matched
    @test result[:events].native == [:advice]
    @test result[:events].woven == [:native]
end

struct ComparedSharedType{L, R} end

@testset "Comparison names traverse shared types and preserve explicit names" begin
    collect_names(x) = AspectWeaver.Tools.comparison_source_names!(Set{String}(), x)
    leaf = ComparedHashTypes.var"#Box#1"
    shared = leaf
    for _ = 1:20
        shared = ComparedSharedType{shared, shared}
    end
    expected = collect_names(leaf)
    push!(expected, "ComparedSharedType")
    @test collect_names(Expr(:block, QuoteNode(shared), shared)) == expected
    @test collect_names(Union{ComparedSharedType{leaf, leaf}, Nothing}) ==
          union(expected, Set(["Nothing"]))
    @test collect_names(ComparedSharedType) == Set(["ComparedSharedType"])
    @test collect_names(
        Expr(:block, QuoteNode(identity), GlobalRef(ComparedHashTypes, Symbol("#Box#1")))
    ) == union(collect_names(identity), collect_names(leaf))
    for modes in ((:value,), (:value_type,), (:exception,), (:value_type, :exception), ())
        result = compare_woven(Expr(:block, QuoteNode(shared)), Aspect[]; compare = modes)
        @test result.matched
        @test result.native.value === shared
        @test result.woven.value === shared
        @test length(result.observations) == length(modes)
    end
    setup = Expr(:block, QuoteNode(shared))
    for modes in ((:observation,), (:events,), (:identity,), (:counts,))
        result = compare_woven(
            Expr(:block, 1),
            Aspect[];
            setup,
            compare = modes,
            observe = (_, value) -> value,
            events = (_, _) -> [:event],
            identity = (_, value) -> [value],
            counts = (_, _) -> (calls = 1,)
        )
        @test result.matched
    end
    first_type = ComparedSharedType{leaf, leaf}
    other = ComparedHashTypes.var"#Box#2"
    second_type = ComparedSharedType{other, other}
    setup = Expr(:block, :(f() = $first_type()), :(g() = $second_type()))
    replacement =
        Aspect(PC(:call_function; pattern = :f), @AdviceAround(_ -> :(_ -> $second_type())))
    @test compare_woven(:(f()), Aspect[]; setup, compare = (:value_type,)).matched
    @test !compare_woven(:(f()), [replacement]; setup, compare = (:value_type,)).matched
end

struct EventOrderPoison end
const event_order_poison_calls = Ref(0)
Base.show(::IO, ::EventOrderPoison) = (event_order_poison_calls[] += 1; error("show"))
Base.string(::EventOrderPoison) = (event_order_poison_calls[] += 1; error("string"))
Base.hash(::EventOrderPoison, ::UInt) = (event_order_poison_calls[] += 1; error("hash"))
Base.isequal(::EventOrderPoison, ::Any) =
    (event_order_poison_calls[] += 1; error("isequal"))
Base.isequal(::Any, ::EventOrderPoison) =
    (event_order_poison_calls[] += 1; error("isequal"))
Base.:(==)(::EventOrderPoison, ::Any) = (event_order_poison_calls[] += 1; error("equality"))
Base.:(==)(::Any, ::EventOrderPoison) = (event_order_poison_calls[] += 1; error("equality"))
event_order_result(events; native = events) = BehaviorComparison(
    true,
    ObservationComparison[],
    (events = native,),
    (events = events,),
    nothing
)

@testset "Saved events require strictly earlier prerequisites" begin
    rules = [(:audit, :finish)]
    for events in ([:start, :audit, :finish], [:audit, :start, :finish])
        checked = check_event_order(event_order_result(events), rules)
        @test checked == (
            passed = true,
            status = "success",
            side = "woven",
            event_count = 3,
            rule_count = 1,
            violations = NamedTuple{(:rule_index, :event_index), Tuple{Int, Int}}[]
        )
    end
    for events in ([:start, :finish, :audit], [:finish, :audit, :finish])
        checked = check_event_order(event_order_result(events), rules)
        @test !checked.passed && checked.status == "order_violation"
        @test checked.violations ==
              [(rule_index = 1, event_index = events[1] === :finish ? 1 : 2)]
    end
    repeated = check_event_order(
        event_order_result([:finish, :finish, :audit, :finish]),
        [(:audit, :finish), (:audit, :finish), (:start, :audit)]
    )
    @test repeated.violations == [
        (rule_index = 1, event_index = 1),
        (rule_index = 1, event_index = 2),
        (rule_index = 2, event_index = 1),
        (rule_index = 2, event_index = 2),
        (rule_index = 3, event_index = 3)
    ]
    @test check_event_order(event_order_result([:audit, :finish, :finish]), rules).passed
    @test check_event_order(event_order_result([:finish, :finish]), [(:finish, :finish)]).violations ==
          [(rule_index = 1, event_index = 1)]
    for events in (Symbol[], [:other], [:audit])
        @test check_event_order(event_order_result(events), rules).passed
    end
    for events in (Symbol[], [:finish])
        @test check_event_order(event_order_result(events), []).passed
    end
    mixed = event_order_result(Any[:audit, "finish", :finish, "audit", "finish"])
    @test check_event_order(mixed, [("audit", "finish")]).violations ==
          [(rule_index = 1, event_index = 2)]
    @test check_event_order(mixed, [(:audit, :finish)]).passed
    @test check_event_order(event_order_result(["雪", "終"]), [("雪", "終")]).passed
    @test !check_event_order(
        event_order_result([:finish]; native = [:audit, :finish]),
        rules
    ).passed
    @test check_event_order(
        event_order_result([:finish]; native = [:audit, :finish]),
        rules;
        side = :native
    ).passed
    for rs in ([], rules)
        unavailable = check_event_order(event_order_result(nothing), rs)
        @test unavailable == (
            passed = false,
            status = "events_unavailable",
            side = "woven",
            event_count = nothing,
            rule_count = length(rs),
            violations = NamedTuple{(:rule_index, :event_index), Tuple{Int, Int}}[]
        )
    end
end

@testset "Event order validation rejects payloads without invoking them" begin
    poison = EventOrderPoison()
    corrupt = BehaviorComparison(true, ObservationComparison[], (;), (;), poison)
    for side in ("woven", :other, nothing, 1, poison)
        err = try
            check_event_order(corrupt, Any[poison]; side)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test err.msg == "side must be :native or :woven"
    end
    for rule in (
        poison,
        :audit,
        "audit",
        (:a,),
        (:a, :b, :c),
        [:a, :b],
        (:a, poison),
        (poison, :b),
        (1, :b),
        (SubString("audit", 1, 2), :b)
    )
        err = try
            check_event_order(corrupt, Any[rule])
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test err.msg == "rules must be pairs of Symbol or String event names"
    end
    for side in (:native, :woven)
        @test_throws ArgumentError check_event_order(corrupt, []; side)
        for events in (
            poison,
            (:a, :b),
            1,
            "audit",
            Any[:a, poison],
            Any[1],
            Any[SubString("audit", 1, 2)]
        )
            for rules in ([], [(:a, :b)])
                @test_throws ArgumentError check_event_order(
                    event_order_result(events),
                    rules;
                    side
                )
            end
        end
    end
    @test event_order_poison_calls[] == 0
end

@testset "Saved event checks neither rerun hooks nor alter comparisons" begin
    counters = zeros(Int, 6)
    setup = _ -> (counters[1] += 1)
    run = (_, _) -> (counters[2] += 1; 1)
    observe = (_, _) -> (counters[3] += 1; :observed)
    events = (_, _) -> (counters[4] += 1; [:finish, :audit, :finish])
    identity = (_, _) -> (counters[5] += 1; [1])
    counts = (_, _) -> (counters[6] += 1; [1])
    saved = compare_woven(
        :(
            begin
                nothing
            end
        ),
        Aspect[];
        setup,
        run,
        observe,
        events,
        identity,
        counts,
        compare = (:value,)
    )
    before = copy(counters)
    observations = copy(saved.observations)
    native, woven, ast = saved.native, saved.woven, saved.woven_code
    trace = copy(woven.events)
    rules = [(:audit, :finish)]
    old_rules = copy(rules)
    for side in (:native, :woven)
        @test check_event_order(saved, rules; side).violations ==
              [(rule_index = 1, event_index = 1)]
    end
    @test counters == before == fill(2, 6)
    @test saved.matched && saved.observations == observations
    @test saved.native === native && saved.woven === woven && saved.woven_code === ast
    @test saved.woven.events === woven.events && woven.events == trace && rules == old_rules
    @test only(saved.observations).name === :value
    for kwargs in ((;), (events = nothing,))
        missing = compare_woven(:(
            begin
                nothing
            end
        ), Aspect[]; kwargs...)
        @test check_event_order(missing, []).status == "events_unavailable"
    end
    empty = compare_woven(:(
        begin
            nothing
        end
    ), Aspect[]; events = (_, _) -> Symbol[])
    @test check_event_order(empty, []).passed
    @test check_event_order(empty, []).event_count == 0
    thrown = compare_woven(
        :(
            begin
                push!(log, :finish)
                error("expected")
            end
        ),
        Aspect[];
        setup = :(log = Symbol[]),
        events = :log
    )
    @test thrown.matched && thrown.native.threw && thrown.woven.threw
    @test check_event_order(thrown, rules).violations == [(rule_index = 1, event_index = 1)]
    ignored_calls = Ref(0)
    ignored = event -> (ignored_calls[] += 1; event === :audit)
    traced = compare_woven(
        quote
            finish() = (push!(log, :finish); 1)
            finish()
        end,
        [compare_before(:finish, :(push!(log, :audit)))];
        setup = :(log = Symbol[]),
        events = :log,
        intentional_events = ignored
    )
    before_ignored = ignored_calls[]
    @test traced.matched && traced[:events].woven == [:finish]
    @test check_event_order(traced, rules).passed
    @test !check_event_order(traced, rules; side = :native).passed
    @test ignored_calls[] == before_ignored
    @test traced.woven.events == [:audit, :finish] && traced.matched
    poison = EventOrderPoison()
    raw = BehaviorComparison(
        false,
        [ObservationComparison(:value, false, poison, poison)],
        (events = [:audit, :finish], value = poison),
        (events = [:audit, :finish], callback = poison),
        poison
    )
    checked = check_event_order(raw, rules)
    @test checked.passed && !raw.matched
    @test keys(checked) == (:passed, :status, :side, :event_count, :rule_count, :violations)
    @test checked.passed isa Bool && checked.status isa String && checked.side isa String
    @test checked.event_count isa Int && checked.rule_count isa Int
    @test event_order_poison_calls[] == 0
end

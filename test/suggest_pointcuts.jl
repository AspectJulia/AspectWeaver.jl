@testset "Example-driven Pointcut candidates and canonical evidence" begin
    AJ = AspectWeaver
    code = quote
        @attr target save_order(order)
        save_order(order, retries)
        load_order(id)
    end
    saved = deepcopy(code)
    result = suggest_pointcuts(code)
    @test code == saved
    @test result.status == :ok && length(result.targets) == 1
    @test isempty(result.unsupported_targets) && isempty(result.diagnostics)
    candidate(pc) = only(filter(c -> c.dsl == repr(pc), result.candidates))
    broad = candidate(PC(:call_function; pattern = :save_order))
    exact = candidate(PC(:call_function; pattern = :save_order, argc = 1))
    tagged = candidate(PC(:call_function) & Tagged(:target))
    @test (broad.hit_count, broad.missed_count, broad.extra_count) == (1, 0, 1)
    @test (exact.hit_count, exact.missed_count, exact.extra_count) == (1, 0, 0)
    @test (tagged.hit_count, tagged.missed_count, tagged.extra_count) == (1, 0, 0)
    @test !exact.requires_tag && tagged.requires_tag
    @test :hit_count in propertynames(exact)
    @test first(result.candidates).hit_count == 1
    @test first(result.candidates).extra_count == 0 &&
          !first(result.candidates).requires_tag
    @test length(unique(c.dsl for c in result.candidates)) == length(result.candidates)
    @test length(filter(c -> c.hit_count == 1 && c.extra_count == 0, result.candidates)) > 1
    @test getproperty.(suggest_pointcuts(code).candidates, :dsl) ==
          getproperty.(result.candidates, :dsl)
    for c in result.candidates
        @test repr(parse_pointcut(c.dsl)) == c.dsl
        selection = select_joinpoints(code, c.pointcut).occurrences
        signature(o) = (
            o.path,
            o.kind,
            o.expression_type,
            o.location.position,
            o.location.file,
            o.location.line
        )
        stored = sort([c.hits; c.extra]; by = o -> o.id) # IDs compared only inside result.
        @test signature.(selection) == signature.(stored)
        @test c.hit_count + c.missed_count == length(result.targets)
        @test isempty(intersect(getproperty.(c.hits, :id), getproperty.(c.extra, :id)))
    end
    occurrence = only(exact.hits)
    ast = result.selection_input
    for i in occurrence.location.position
        ast = AJ.Weaving.ex_args(ast)[i]
    end
    @test AJ.Weaving.to_nativeexpr(ast) == :(save_order(order))
    preview = preview_weave(code, [Aspect(exact.pointcut, @AdviceNothing())])
    @test preview.summary.selected_count == 1
    rendered = render_suggestions(result; limit = 2)
    @test occursin("Showing 2 of", rendered)
    @test occursin("requires tag", rendered)
    @test occursin("this input only", rendered)
    @test occursin("Pointcut suggestions", sprint(show, MIME"text/plain"(), result))
    @test_throws ArgumentError render_suggestions(result; limit = -1)
    empty!(result.selection_input.args)
    @test code == saved
end

@testset "Active tags, unsupported targets and utility side-effect contract" begin
    AJ = AspectWeaver
    for tag in (Symbol(""), Symbol("two tags"))
        @test_throws ArgumentError suggest_pointcuts(:(f()); tag = tag)
    end
    @test_throws TypeError suggest_pointcuts(:(f()); tag = "target")
    for input in (
        :(f()),
        Expr(:quote, :(@attr target f())),
        Expr(:inert, :(@attr target f())),
        :(@attr target begin
            f()
            g()
        end)
    )
        result = suggest_pointcuts(input)
        @test result.status == :missing_tag
        @test isempty(result.targets) && isempty(result.candidates)
        @test isempty(result.unsupported_targets)
        @test occursin("No active selectable", render_suggestions(result))
    end
    inner = suggest_pointcuts(:(f(@attr target g())))
    @test length(inner.targets) == 1 && only(inner.targets).kind == :call
    @test any(c -> !c.requires_tag && c.hit_count == 1, inner.candidates)
    outer = suggest_pointcuts(:(@attr target f(g())))
    @test length(outer.targets) == 1
    @test any(c -> c.dsl == repr(PC(:call_function; pattern = :f)), outer.candidates)
    ancestor = suggest_pointcuts(:(@attr target function work()
        ;f();
    end))
    @test length(ancestor.targets) == 1 && only(ancestor.targets).kind == :function
    @test all(c -> !occursin("Within(", c.dsl), ancestor.candidates)
    custom = suggest_pointcuts(:(@attr chosen f()); tag = :chosen)
    @test length(custom.targets) == 1 && custom.tag == :chosen
    publicmacro = suggest_pointcuts(:(@attr target macro example()
        ;nothing;
    end))
    @test publicmacro.status == :unsupported_targets
    @test length(publicmacro.targets) == length(publicmacro.unsupported_targets) == 1
    @test isempty(publicmacro.candidates)
    # Preprocessing turns `@attr` into metadata without expanding the macros it
    # wraps: they are user code, expanded only where the output is evaluated. An
    # undefined macro under `@attr` is therefore selectable syntax, as when the
    # metadata is attached directly.
    for target in (
        :(@attr target @unknown_macro f()),
        AJ.Weaving.appendmeta(:target, :(@unknown_macro f()))
    )
        unsupported = suggest_pointcuts(target)
        @test unsupported.status == :unsupported_targets
        @test length(unsupported.targets) == length(unsupported.unsupported_targets) == 1
        @test isempty(unsupported.candidates)
    end
    mixed = suggest_pointcuts(
        Expr(
            :block,
            :(@attr target f()),
            AJ.Weaving.appendmeta(:target, :(@unknown_macro g()))
        )
    )
    @test mixed.status == :unsupported_targets
    @test length(mixed.targets) == 2 && length(mixed.unsupported_targets) == 1
    @test all(c -> c.missed_count >= 1, mixed.candidates)
    @test all(
        c -> only(mixed.unsupported_targets).id in getproperty.(c.missed, :id),
        mixed.candidates
    )
    @test occursin("no dedicated generation family", render_suggestions(mixed))
    # Program bodies are not executed; preprocessing follows select_joinpoints.
    counter = Ref(0)
    suggest_pointcuts(:(@attr target increment!($counter)))
    @test counter[] == 0
    mktempdir() do dir
        path = joinpath(dir, "included.jl")
        write(path, "@attr target included(1)\nerror(\"must not evaluate\")\n")
        result = suggest_pointcuts(:(include("included.jl")); dir = dir)
        @test length(result.targets) == 1
        @test any(c -> c.hit_count == 1, result.candidates)
    end
    @test_throws SystemError suggest_pointcuts(
        :(include("missing-suggestion-file.jl"));
        strict = false
    )
    malformed =
        Expr(:block, Expr(:function, :unsupported, Expr(:block)), :(@attr target f()))
    @test_throws ArgumentError suggest_pointcuts(malformed)
    tolerant = suggest_pointcuts(malformed; strict = false)
    @test length(tolerant.targets) == 1
    @test only(tolerant.diagnostics).kind == :unsupported
end

@testset "Syntax families, flags and only static arity" begin
    AJ = AspectWeaver
    loopcode = quote
        @attr target for i = 1:2
            i
        end
    end
    cases = [
        (:(@attr target x = 1), PC(:assignment; pattern = :x)),
        (:(@attr target a[1] = 2), PC(:assignment_array; pattern = :a)),
        (:(@attr target a.field = 2), PC(:assignment_struct; pattern = :a)),
        (:(@attr target a[1]), PC(:reference_array; pattern = :a)),
        (:(@attr target a.field), PC(:reference_struct; pattern = :a)),
        (:(@attr target x += 1), PC(:update_assignment; pattern = :x, op = :+)),
        (:(@attr target function named(x)
            ;x;
        end), PC(:execution_function; pattern = :named)),
        (:(@attr target (x -> x)), PC(:execution_arrow)),
        (:(@attr target function (x)
            ;x;
        end), PC(:execution_anonymous_function)),
        (:(@attr target module App
        ; end), PC(:module; pattern = :App)),
        (
            :(@attr target baremodule Bare
            ; end),
            PC(:module; pattern = :Bare, notbare = false)
        ),
        (:(@attr target struct Item
            ;x;
        end), PC(:struct; pattern = :Item)),
        (
            :(@attr target mutable struct Mutable
                ;x;
            end),
            PC(:struct; pattern = :Mutable, mutable = true)
        ),
        (loopcode, PC(:for; iterc = 1))
    ]
    for (code, expected) in cases
        result = suggest_pointcuts(code)
        @test result.status == :ok
        @test any(c -> c.dsl == repr(expected) && c.hit_count == 1, result.candidates)
        @test any(
            c -> c.requires_tag && c.missed_count == 0 && c.extra_count == 0,
            result.candidates
        )
    end
    # The generator itself, rather than the enclosing comprehension, is labelled.
    generator = Expr(:generator, :i, Expr(:(=), :i, :(1:2)))
    result = suggest_pointcuts(AJ.Weaving.appendmeta(:target, generator))
    @test any(c -> c.dsl == repr(PC(:generator; iterc = 1)), result.candidates)
    doexpr = :(map([1]) do x
        ;x;
    end)
    callback = doexpr.args[2]
    doexpr.args[2] = AJ.Weaving.appendmeta(:target, callback)
    result = suggest_pointcuts(doexpr)
    @test any(c -> c.dsl == repr(PC(:execution_do_block)), result.candidates)
    for code in (:(@attr target f(xs...)), :(@attr target f(1, xs...; key = 2)))
        result = suggest_pointcuts(code)
        @test all(c -> !occursin(r"argc=[0-9]", c.dsl), result.candidates)
    end
    keyword = suggest_pointcuts(:(@attr target f(1; key = 2)))
    @test any(
        c -> c.dsl == repr(PC(:call_function; pattern = :f, argc = 1)),
        keyword.candidates
    )
end

@testset "Occurrence identity, lexical scope and bounded complete fallback" begin
    AJ = AspectWeaver
    alias = suggest_pointcuts(:(@attr target 1 |> identity))
    @test length(alias.targets) == 2
    @test alias.targets[1].location.position == alias.targets[2].location.position
    @test alias.targets[1].id != alias.targets[2].id
    @test any(c -> c.hit_count == 2 && c.extra_count == 0, alias.candidates)
    shared = :(@attr target f())
    repeated = suggest_pointcuts(Expr(:block, shared, shared))
    @test length(repeated.targets) == 2
    @test repeated.targets[1].path == repeated.targets[2].path
    @test repeated.targets[1].id != repeated.targets[2].id
    @test repeated.targets[1].location.position != repeated.targets[2].location.position
    lexical = suggest_pointcuts(quote
        module Outer
        baremodule Bare
        function work()
            if true
                @attr target f()
            end
        end
        f()
        end
        end
        module Other
        f()
        end
    end)
    byfunction =
        PC(:call_function; pattern = :f) & Within(PC(:execution_function; pattern = :work))
    bymodule =
        PC(:call_function; pattern = :f) &
        Within(PC(:module; notbare = false) & ModulePath((:Outer, :Bare)))
    bynormal =
        PC(:call_function; pattern = :f) & Within(PC(:module) & ModulePath((:Outer,)))
    @test any(c -> c.dsl == repr(byfunction) && c.extra_count == 0, lexical.candidates)
    @test any(c -> c.dsl == repr(bymodule) && c.extra_count == 1, lexical.candidates)
    @test any(c -> c.dsl == repr(bynormal) && c.extra_count == 1, lexical.candidates)
    nested = :(@attr target f())
    for name in (:f6, :f5, :f4, :f3, :f2, :f1)
        nested = Expr(:function, Expr(:call, name), Expr(:block, nested))
    end
    deep = suggest_pointcuts(nested)
    scoped = filter(c -> occursin("Within(", c.dsl), deep.candidates)
    @test !isempty(scoped)
    @test all(
        c -> !occursin("pattern=:f1,", c.dsl) && !occursin("pattern=:f2,", c.dsl),
        scoped
    )
    @test any(c -> occursin("pattern=:f6,", c.dsl), scoped)
    transparent = :(@attr target f())
    for _ = 1:8
        transparent = Expr(:block, transparent)
    end
    transparent = Expr(:function, Expr(:call, :transparent_work), Expr(:block, transparent))
    transparent_result = suggest_pointcuts(transparent)
    transparent_scope =
        PC(:call_function; pattern = :f) &
        Within(PC(:execution_function; pattern = :transparent_work))
    @test any(
        c -> c.dsl == repr(transparent_scope) && c.hit_count == 1,
        transparent_result.candidates
    )
    many = Expr(
        :block,
        [:(@attr target $(Symbol("target_", i))(1)) for i = 1:40]...,
        :(@attr target x = 2),
        :(@attr target mutable struct Item
            ; end),
        :(@attr target baremodule Bare
        ; end)
    )
    result = suggest_pointcuts(many)
    @test result.union_truncated
    @test length(result.targets) == 43 && isempty(result.unsupported_targets)
    @test any(
        c -> c.requires_tag && c.hit_count == 43 && c.extra_count == 0,
        result.candidates
    )
    @test all(
        t -> any(c -> t.id in getproperty.(c.hits, :id), result.candidates),
        result.targets
    )
    @test length(result.candidates) <= length(result.targets) * 48 + 2
    @test result.generation_limits.specific_union_branches == 32
    @test occursin("union_truncated=true", render_suggestions(result; limit = 0))
    for c in result.candidates
        @test repr(parse_pointcut(c.dsl)) == c.dsl
    end
end

@testset "Inspection contexts and @. expansion share one prepared snapshot" begin
    occurrence(o) = (
        o.id,
        o.path,
        o.kind,
        o.expression_type,
        o.location.position,
        o.location.file,
        o.location.line
    )
    function evidence(result)
        (
            result.selection_input,
            result.tag,
            occurrence.(result.targets),
            occurrence.(result.unsupported_targets),
            [
                (
                    c.dsl,
                    occurrence.(c.hits),
                    occurrence.(c.missed),
                    occurrence.(c.extra),
                    c.requires_tag,
                    c.explanation
                ) for c in result.candidates
            ],
            [(d.kind, d.message) for d in result.diagnostics],
            result.status,
            result.generation_limits,
            result.union_truncated
        )
    end
    code = quote
        @attr target dest = 1
        @. dest = h(xs) * 2
        @attr chosen h(xs)
    end
    saved = deepcopy(code)
    plain = suggest_pointcuts(code)
    expanded = suggest_pointcuts(code; expand_dot_macro = true)
    @test evidence(suggest_pointcuts(code; expand_dot_macro = false)) == evidence(plain)
    @test occursin("@__dot__", string(plain.selection_input))
    @test !occursin("@__dot__", string(expanded.selection_input))
    @test evidence(plain) != evidence(expanded)
    dest = PC(:assignment; pattern = :dest)
    for setting in (false, true)
        context = prepare_inspection_context(code; expand_dot_macro = setting)
        direct = setting ? expanded : plain
        @test evidence(suggest_pointcuts(context)) == evidence(direct)
        # A warm query cache from selection or earlier suggestions gives the same result.
        select_joinpoints(context, dest)
        for tag in (:target, :chosen)
            @test evidence(suggest_pointcuts(context; tag = tag)) ==
                  evidence(suggest_pointcuts(code; tag = tag, expand_dot_macro = setting))
        end
        result = suggest_pointcuts(context)
        @test evidence(result) == evidence(direct)
        empty!(result.selection_input.args)
        @test evidence(suggest_pointcuts(context)) == evidence(direct)
        @test_throws ArgumentError suggest_pointcuts(context; tag = Symbol(""))
        @test_throws MethodError suggest_pointcuts(context; dir = pwd())
    end
    @test code == saved
    malformed =
        Expr(:block, Expr(:function, :unsupported, Expr(:block)), :(@attr target f()))
    context = prepare_inspection_context(malformed; strict = false)
    tolerant = suggest_pointcuts(context)
    @test evidence(tolerant) == evidence(suggest_pointcuts(malformed; strict = false))
    empty!(tolerant.diagnostics)
    @test length(suggest_pointcuts(context).diagnostics) == 1
    @test length(context.diagnostics) == 1
    mktempdir() do dir
        path = joinpath(dir, "included.jl")
        write(path, "@attr target included(1)\n")
        input = :(include("included.jl"))
        context = prepare_inspection_context(input; dir = dir)
        direct = suggest_pointcuts(input; dir = dir)
        rm(path)
        # The context never rereads includes.
        @test evidence(suggest_pointcuts(context)) == evidence(direct)
    end
end

@testset "Pointcut suggestion misses are the targets without the hits" begin
    code = Expr(
        :block,
        (:(@attr target $(Symbol("p", i % 3))(1, $i)) for i = 1:9)...,
        (:(@attr target $(Symbol("g", i))(1)) for i = 1:4)...
    )
    result = suggest_pointcuts(code)
    @test length(result.targets) == 13
    counts = Set{Int}()
    for c in result.candidates
        hitids = Set(o.id for o in c.hits)
        expected = filter(o -> !(o.id in hitids), result.targets)
        m = c.missed
        push!(counts, length(m))
        @test m isa AbstractVector{JoinPointOccurrence}
        @test length(m) == c.missed_count == length(expected)
        @test collect(m) == expected && m == expected
        @test [m[i] for i in eachindex(m)] == expected
        @test repr(m) == repr(expected)
        @test sprint(show, MIME"text/plain"(), m) ==
              sprint(show, MIME"text/plain"(), expected)
        @test_throws BoundsError m[length(m)+1]
    end
    # Both stored sides occur: few hits (complement) and few misses (list).
    @test any(in(1:6), counts) && any(>=(7), counts) && 0 in counts
end

@testset "Name-specific candidates select what their own evaluation selects" begin
    code = Expr(
        :block,
        (:(@attr target $(Symbol("g", i))(1)) for i = 1:6)...,
        :(@attr target $(Symbol("a'b\"c"))(1)),
        :($(Symbol("a'b\"c"))(2, 3)),
        :(@attr target x = 1),
        :(@attr target x += 1),
        :(@attr target a[1] = 2),
        :(@attr target a.b = 2),
        :(@attr target z = a[1]),
        :(@attr target module M1 end),
        :(@attr target struct S1 end),
        :(@attr target 1 * 2),
        :(x = 3),
        :(g1(4)),
        Expr(
            :function,
            :(w()),
            Expr(:block, :(@attr target g7(1)), :(@attr target h(1)), :(g7(2)))
        ),
        :(function w2() end)
    )
    context = prepare_inspection_context(code)
    # A selection the context cached first is reused, not replaced.
    @test length(select_joinpoints(context, @PointcutCallFunction(:g1)).occurrences) == 2
    for result in (suggest_pointcuts(code), suggest_pointcuts(context))
        @test result.status == :ok
        named = 0
        for c in result.candidates
            selected = select_joinpoints(code, c.pointcut).occurrences
            occursin("pattern", c.dsl) && (named += 1)
            targetids = Set(o.id for o in result.targets)
            @test [o.id for o in c.hits] == [o.id for o in selected if o.id in targetids]
            @test [o.id for o in c.extra] == [o.id for o in selected if !(o.id in targetids)]
        end
        @test named > 20
    end
end

@testset "Negative examples demote candidates that select them" begin
    code = quote
        @attr target save_order(order)
        @attr avoid save_order(order, retries)
        load_order(id)
    end
    saved = deepcopy(code)
    plain = suggest_pointcuts(code)
    result = suggest_pointcuts(code; negative_tag = :avoid)
    @test code == saved
    # Omitting negative_tag keeps the previous result and adds empty evidence.
    @test plain.negative_tag === nothing && plain.separable === nothing
    @test isempty(plain.negatives)
    @test all(c -> isempty(c.forbidden_hits) && c.forbidden_count == 0, plain.candidates)
    @test :forbidden_count in propertynames(first(plain.candidates))
    @test !occursin("forbidden", render_suggestions(plain))
    @test result.negative_tag == :avoid && result.status == :ok
    @test [(o.id, o.path) for o in result.targets] == [(o.id, o.path) for o in plain.targets]
    @test length(result.negatives) == 1
    negative = only(result.negatives)
    @test only(plain.targets).id != negative.id
    candidate(pc) = only(filter(c -> c.dsl == repr(pc), result.candidates))
    broad = candidate(PC(:call_function; pattern = :save_order))
    exact = candidate(PC(:call_function; pattern = :save_order, argc = 1))
    @test [o.id for o in broad.forbidden_hits] == [negative.id]
    @test broad.forbidden_count == 1 && exact.forbidden_count == 0
    # Forbidden hits are the selected negative examples, so they are also extras.
    for c in result.candidates
        extraids = Set(o.id for o in c.extra)
        @test all(o -> o.id in extraids, c.forbidden_hits)
    end
    @test Set(c.dsl for c in result.candidates) == Set(c.dsl for c in plain.candidates)
    ranks = [c.forbidden_count > 0 for c in result.candidates]
    @test issorted(ranks) && any(ranks) && !all(ranks)
    # Within each group the previous order is kept.
    demoted = Set(c.dsl for c in result.candidates if c.forbidden_count > 0)
    @test [c.dsl for c in result.candidates] == [
        [c.dsl for c in plain.candidates if !(c.dsl in demoted)]
        [c.dsl for c in plain.candidates if c.dsl in demoted]
    ]
    @test result.separable === true
    first_candidate = first(result.candidates)
    @test first_candidate.forbidden_count == 0 && first_candidate.missed_count == 0
    rendered = render_suggestions(result)
    @test occursin("forbidden", rendered) && occursin("negative_tag=avoid", rendered)

    # Tag-free candidates cannot separate the examples; tagged ones do not count.
    inseparable = quote
        @attr target f(x)
        @attr avoid f(y)
    end
    unsplit = suggest_pointcuts(inseparable; negative_tag = :avoid)
    @test unsplit.separable === false
    @test all(
        c -> c.requires_tag || c.forbidden_count > 0 || c.missed_count > 0,
        unsplit.candidates
    )
    @test any(c -> c.requires_tag && c.forbidden_count == 0, unsplit.candidates)
    @test occursin("No tag-free candidate", render_suggestions(unsplit))

    # A negative tag with no active occurrence gives empty forbidden hits.
    absent = suggest_pointcuts(code; negative_tag = :missing)
    @test isempty(absent.negatives) && absent.separable === true
    @test [c.dsl for c in absent.candidates] == [c.dsl for c in plain.candidates]

    @test_throws ArgumentError suggest_pointcuts(code; negative_tag = :target)
    @test_throws ArgumentError suggest_pointcuts(code; negative_tag = Symbol(""))
    context = prepare_inspection_context(code)
    fromcontext = suggest_pointcuts(context; negative_tag = :avoid)
    @test [(c.dsl, [o.id for o in c.forbidden_hits]) for c in fromcontext.candidates] == [(c.dsl, [o.id for o in c.forbidden_hits]) for c in result.candidates]
    @test fromcontext.separable === true
    @test [c.dsl for c in suggest_pointcuts(context).candidates] == [c.dsl for c in plain.candidates]
    @test_throws ArgumentError suggest_pointcuts(context; negative_tag = :target)
end

@testset "Declared argument signatures distinguish definitions of one name" begin
    counts(c) = (c.hit_count, c.missed_count, c.extra_count)
    find(result, pc) = only(filter(c -> c.dsl == repr(pc), result.candidates))
    roundtrip(result, code) =
        for c in result.candidates
            @test repr(parse_pointcut(c.dsl)) == c.dsl
            selected = select_joinpoints(code, c.pointcut).occurrences
            @test length(selected) == c.hit_count + c.extra_count
        end

    # Two definitions of one name differ only in the written annotation.
    code = quote
        module Records
        @attr target load_record(x::Int) = x
        load_record(x::AbstractString) = x
        end
    end
    result = suggest_pointcuts(code)
    signature = PC(:execution_function; pattern = :load_record, args = [AType(:Int)])
    exact = find(result, signature)
    @test counts(exact) == (1, 0, 0) && !exact.requires_tag
    @test counts(find(result, PC(:execution_function; args = [AType(:Int)]))) == (1, 0, 0)
    # The candidates without the signature keep their evidence.
    named = PC(:execution_function; pattern = :load_record)
    @test counts(find(result, named)) == (1, 0, 1)
    scope = Within(PC(:module) & ModulePath((:Records,)))
    @test counts(find(result, named & scope)) == (1, 0, 1)
    @test counts(find(result, named & Tagged(:target))) == (1, 0, 0)
    best = first(result.candidates)
    @test counts(best) == (1, 0, 0) && !best.requires_tag
    @test occursin("args=ArgumentSpec[", best.dsl)
    @test length(result.candidates) <= length(result.targets) * 48 + 2
    roundtrip(result, code)

    # Positional names are wildcards; the annotation is kept as written.
    renamed = quote
        @attr target f(a::Vector{Int}) = a
        f(b::Vector{Int}) = b
        f(c::Vector) = c
    end
    result = suggest_pointcuts(renamed)
    vector =
        find(result, PC(:execution_function; pattern = :f, args = [AType(:(Vector{Int}))]))
    @test counts(vector) == (1, 0, 1)
    @test !any(c -> occursin(":a,", c.dsl) || occursin(":b,", c.dsl), result.candidates)
    roundtrip(result, renamed)

    # Keyword names are kept, and their written order does not matter.
    keywords = quote
        @attr target g(x; b = 1, a = 2) = x
        g(y; a = 3, b = 4) = y
        g(z; a = 5) = z
    end
    result = suggest_pointcuts(keywords)
    keyed = PC(
        :execution_function;
        pattern = :g,
        args = [AAny(), KAAny(:b; hasdefault = true), KAAny(:a; hasdefault = true)]
    )
    @test counts(find(result, keyed)) == (1, 0, 1)
    roundtrip(result, keywords)

    # Defaults and varargs are kept; the default value is not a condition.
    flags = quote
        @attr target h(x = 1) = x
        h(x) = x
        h(xs...) = xs
        h(y = 99) = y
    end
    result = suggest_pointcuts(flags)
    defaulted = find(
        result,
        PC(:execution_function; pattern = :h, args = [AAny(; hasdefault = true)])
    )
    @test counts(defaulted) == (1, 0, 1)
    @test !any(c -> occursin("99", c.dsl), result.candidates)
    varflags = quote
        h(x = 1) = x
        @attr target h(xs...) = xs
    end
    result = suggest_pointcuts(varflags)
    @test counts(find(result, PC(:execution_function; pattern = :h, args = [VAAny()]))) ==
          (1, 0, 0)
    roundtrip(result, varflags)

    # The specific union ends with the signature; the tagged union keeps the family.
    union = quote
        @attr target load_record(x::Int) = x
        load_record(x::AbstractString) = x
        @attr target save_record(x) = x
    end
    result = suggest_pointcuts(union)
    specific =
        PC(:execution_function; pattern = :load_record, args = [AType(:Int)]) |
        PC(:execution_function; pattern = :save_record, args = [AAny()])
    @test counts(find(result, specific)) == (2, 0, 0)
    @test counts(find(result, PC(:execution_function) & Tagged(:target))) == (2, 0, 0)
    roundtrip(result, union)

    # Arrow and do callbacks take the signature of their own declaration.
    arrows = quote
        map(@attr(target, (x::Int) -> x), [1])
        map((y::String) -> y, ["a"])
    end
    result = suggest_pointcuts(arrows)
    @test counts(find(result, PC(:execution_arrow; args = [AType(:Int)]))) == (1, 0, 0)
    @test counts(find(result, PC(:execution_arrow))) == (1, 0, 1)
    roundtrip(result, arrows)
    doexpr = :(map([1]) do x::Int
        x
    end)
    doexpr.args[2] = AspectWeaver.Weaving.appendmeta(:target, doexpr.args[2])
    docode = Expr(:block, doexpr, :(map(["a"]) do (a, b)
        a
    end))
    result = suggest_pointcuts(docode)
    @test counts(find(result, PC(:execution_do_block; args = [AType(:Int)]))) == (1, 0, 0)
    @test counts(find(result, PC(:execution_do_block))) == (1, 0, 1)
    roundtrip(result, docode)
end

@testset "Advice compatibility of suggested Pointcuts" begin
    code = quote
        @attr target save_order(order)
        save_order(order, retries)
        load_order(id)
    end
    saved = deepcopy(code)
    plain = suggest_pointcuts(code)
    # Omitting advices keeps the previous result and adds empty evidence.
    @test plain.advices === nothing
    @test all(
        c -> c.advice_status === nothing && isempty(c.advice_issues),
        plain.candidates
    )
    @test :advice_status in propertynames(first(plain.candidates))
    @test !occursin("advice", render_suggestions(plain))

    another = suggest_pointcuts(code)
    issue = (occurrence = nothing, status = :unsupported, message = "caller annotation")
    push!(first(plain.candidates).advice_issues, issue)
    @test all(c -> isempty(c.advice_issues), plain.candidates[2:end])
    @test all(c -> isempty(c.advice_issues), another.candidates)
    @test all(c -> isempty(c.advice_issues), suggest_pointcuts(code).candidates)
    empty!(first(plain.candidates).advice_issues)

    # Generators are never called.
    calls = Ref(0)
    before = @AdviceBefore(jp -> (calls[] += 1; :(nothing)))
    checked = suggest_pointcuts(code; advices = before)
    @test code == saved && calls[] == 0
    @test checked.advices === before
    @test [c.dsl for c in checked.candidates] == [c.dsl for c in plain.candidates]
    @test all(c -> c.advice_status == :static_check_passed, checked.candidates)
    @test all(c -> isempty(c.advice_issues), checked.candidates)
    rendered = render_suggestions(checked)
    @test occursin("advice", rendered) && occursin("static_check_passed", rendered)
    @test occursin("not a guarantee", rendered)

    # A call with WithArgs is accepted only after the weave checks its call frame.
    withargs = suggest_pointcuts(code; advices = @AdviceBeforeWithArgs(jp -> :(nothing)))
    @test all(c -> c.advice_status == :check_after_generation, withargs.candidates)
    for c in withargs.candidates
        selected = vcat(c.hits, c.extra)
        @test sort([i.occurrence.id for i in c.advice_issues]) == sort([o.id for o in selected])
        @test all(
            i -> i.status == :check_after_generation && !isempty(i.message),
            c.advice_issues
        )
    end

    # Around rejects pipe calls statically; the static result matches preview_weave.
    piped = quote
        @attr target x |> f
        @attr target g(x)
    end
    around = @AdviceAround(jp -> :(nothing))
    result = suggest_pointcuts(piped; advices = around)
    pipe = only(
        filter(
            c -> c.dsl == repr(PC(:call_function; pattern = :|>, argc = 2)),
            result.candidates
        )
    )
    @test pipe.advice_status == :unsupported
    issue = only(pipe.advice_issues)
    @test issue.status == :unsupported && occursin("pipe", issue.message)
    @test issue.occurrence.id == only(pipe.hits).id
    plain_g = only(
        filter(
            c -> c.dsl == repr(PC(:call_function; pattern = :g, argc = 1)),
            result.candidates
        )
    )
    @test plain_g.advice_status == :check_after_generation
    # A candidate selecting both reports the rejected occurrence as unsupported.
    both = filter(c -> c.hit_count == 2, result.candidates)
    @test !isempty(both) && all(c -> c.advice_status == :unsupported, both)
    trial = preview_weave(piped, [Aspect(pipe.pointcut, around)]; strict = false)
    @test trial.summary.applied_count == 0
    @test any(d -> d.kind == :unsupported && occursin("pipe", d.message), trial.diagnostics)

    # Pointcut-level restrictions are reported once without an occurrence.
    modules = quote
        @attr target module M end
    end
    after = suggest_pointcuts(modules; advices = @AdviceAfter(jp -> :(nothing)))
    @test all(c -> c.advice_status == :unsupported, after.candidates)
    for c in after.candidates
        @test only(c.advice_issues).occurrence === nothing
        @test occursin("Module definitions", only(c.advice_issues).message)
        @test_throws ArgumentError Aspect(c.pointcut, @AdviceAfter(jp -> :(nothing)))
    end
    @test all(
        c -> c.advice_status == :static_check_passed,
        suggest_pointcuts(modules; advices = @AdviceBefore(jp -> :(nothing))).candidates
    )

    # Advice that replaces the joinpoint code is checked only on its generated code.
    rewrite = suggest_pointcuts(code; advices = @AdviceRewrite((jp, ex) -> ex))
    @test all(c -> c.advice_status == :check_after_generation, rewrite.candidates)

    # Generated execution checks the Advice code that its generator returns; the
    # static pass does not promise acceptance, which preview_weave decides.
    generated = quote
        @generated function h(x)
            :(x)
        end
        @attr target function k(x)
            x
        end
    end
    closure = @AdviceBefore(jp -> :(() -> nothing))
    gencheck = suggest_pointcuts(generated; advices = closure)
    broadexec =
        only(filter(c -> c.dsl == repr(PC(:execution_function)), gencheck.candidates))
    @test broadexec.advice_status == :check_after_generation
    genissue = only(broadexec.advice_issues)
    @test genissue.occurrence.id == only(broadexec.extra).id
    @test occursin("capture-free", genissue.message)
    named = only(
        filter(
            c -> c.dsl == repr(PC(:execution_function; pattern = :k)),
            gencheck.candidates
        )
    )
    @test named.advice_status == :static_check_passed
    gentrial =
        preview_weave(generated, [Aspect(broadexec.pointcut, closure)]; strict = false)
    @test gentrial.summary.applied_count == 1
    @test any(
        d -> d.kind == :unsupported && occursin("capture-free", d.message),
        gentrial.diagnostics
    )
    genaround = suggest_pointcuts(generated; advices = around)
    broadaround =
        only(filter(c -> c.dsl == repr(PC(:execution_function)), genaround.candidates))
    @test broadaround.advice_status == :unsupported
    @test occursin("does not support Around", only(broadaround.advice_issues).message)
    @test all(
        c -> c.advice_status == :static_check_passed,
        filter(c -> c.extra_count == 0, genaround.candidates)
    )

    context = prepare_inspection_context(code)
    fromcontext = suggest_pointcuts(context; advices = around)
    direct = suggest_pointcuts(code; advices = around)
    @test [
        (c.dsl, c.advice_status, [i.message for i in c.advice_issues]) for
        c in fromcontext.candidates
    ] == [
        (c.dsl, c.advice_status, [i.message for i in c.advice_issues]) for
        c in direct.candidates
    ]
    @test all(c -> c.advice_status === nothing, suggest_pointcuts(context).candidates)
    combined = suggest_pointcuts(code; negative_tag = :avoid, advices = before)
    @test combined.negative_tag == :avoid && combined.advices === before
end

@testset "Weave-time static rejections are shared with suggestions" begin
    # Each rejection comes from the selection and the Advice alone; the suggestion
    # reports it as unsupported with the message that preview_weave records.
    function shared_rejection(code, advices, needle)
        result = suggest_pointcuts(code; advices)
        @test !isempty(result.candidates)
        for c in result.candidates
            @test c.advice_status == :unsupported
            issue = only(c.advice_issues)
            @test issue.status == :unsupported && occursin(needle, issue.message)
            @test issue.occurrence.id == only(c.hits).id
            trial = preview_weave(code, [Aspect(c.pointcut, advices)]; strict = false)
            @test trial.summary.applied_count == 0
            @test any(
                d -> d.kind == :unsupported && occursin(issue.message, d.message),
                trial.diagnostics
            )
        end
        result
    end
    withargs = @AdviceBeforeWithArgs(jp -> :((args...) -> nothing))
    around = @AdviceAround(jp -> :(nothing))
    after = @AdviceAfter(jp -> :(() -> nothing))
    before = @AdviceBefore(jp -> :(() -> nothing))

    # Broadcast operations reject WithArgs and Around before the other checks.
    broadcast = quote
        @attr target x .+ y
    end
    shared_rejection(broadcast, withargs, "Broadcast operations do not support")
    shared_rejection(broadcast, around, "Broadcast operations do not support")
    dotted = quote
        @attr target f.(x)
    end
    shared_rejection(dotted, around, "Broadcast operations do not support")
    @test all(
        c -> c.advice_status == :static_check_passed,
        suggest_pointcuts(broadcast; advices = before).candidates
    )

    # A constructor `new` in a struct body cannot be passed to a call frame.
    constructor = quote
        struct Cell
            x
            Cell(x) = @attr target new(x)
        end
    end
    shared_rejection(constructor, withargs, "constructor `new`")
    shared_rejection(constructor, around, "constructor `new`")

    # A goto that leaves the joinpoint skips the monitor of exit Advice.
    jumping = quote
        function w()
            @attr target identity(begin
                @goto done
                0
            end)
            @label done
            7
        end
    end
    shared_rejection(jumping, after, "jumps out of the After monitor")
    @test all(
        c -> c.advice_status == :static_check_passed,
        suggest_pointcuts(jumping; advices = before).candidates
    )
end

@testset "Outer placement refusals are reported in suggestions" begin
    before = @AdviceBefore(jp -> :(() -> nothing))
    weave_message(code, pc, advices; kwargs...) =
        try
            weave(code, [Aspect(pc, advices)]; kwargs...)
            nothing
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    # Each candidate selects the refused position, which weave rejects whether or not
    # it is strict; the suggestion reports it with the weave's message.
    refused = (
        (quote
            Base.@view @attr target A[1:2]
        end, "argument of @view"),
        (quote
            Base.@simd @attr target for i in eachindex(A)
                A[i] = f(i)
            end
        end, "argument of @simd"),
        (quote
            @. y = @attr target f(x) + 1
        end, "unexpanded @. argument"),
        (quote
            y = @attr(target, sin.(x)) .+ 1
        end, "inner fused broadcast")
    )
    for (code, needle) in refused
        result = suggest_pointcuts(code; advices = before)
        @test result.status == :ok && !isempty(result.candidates)
        for c in result.candidates
            @test c.advice_status == :unsupported
            issue = only(filter(i -> i.occurrence.id == only(c.hits).id, c.advice_issues))
            @test issue.status == :unsupported && occursin(needle, issue.message)
            @test issue.message == weave_message(code, c.pointcut, before)
            @test issue.message == weave_message(code, c.pointcut, before; strict = false)
            # preview_weave refuses the position with the same error.
            previewed = try
                preview_weave(code, [Aspect(c.pointcut, before)]; strict = false)
                nothing
            catch err
                err isa ArgumentError || rethrow()
                sprint(showerror, err)
            end
            @test previewed == issue.message
        end
        # Advice that inserts nothing leaves the position in place, as weave does.
        @test all(
            c -> c.advice_status == :static_check_passed,
            suggest_pointcuts(code; advices = AspectWeaver.Advices()).candidates
        )
    end

    # A position inside the macro argument and the outermost broadcast stay accepted.
    accepted = (quote
        Base.@view A[@attr(target, f(1)):2]
    end, quote
        y = @attr(target, sin.(x) .+ 1)
    end)
    for code in accepted
        result = suggest_pointcuts(code; advices = before)
        tagfree = filter(c -> c.extra_count == 0, result.candidates)
        @test !isempty(tagfree)
        for c in tagfree
            @test c.advice_status == :static_check_passed
            @test weave_message(code, c.pointcut, before) === nothing
        end
    end
    # A candidate that also selects the inner fused broadcast reports only that one.
    fused = suggest_pointcuts(accepted[2]; advices = before)
    broad = only(filter(c -> c.dsl == repr(PC(:call_function)), fused.candidates))
    @test broad.advice_status == :unsupported
    issue = only(broad.advice_issues)
    @test occursin("inner fused broadcast", issue.message)
    @test issue.occurrence.id == only(broad.extra).id
    @test issue.message == weave_message(accepted[2], broad.pointcut, before)
end

@testset "Ranking saved suggestions under missed and extra limits" begin
    AJ = AspectWeaver
    location(i) = AJ.JoinPointLocation((i,), nothing, nothing, Symbol[])
    occurrence(i) = JoinPointOccurrence(i, "//call[$i]", :call_function, Expr, location(i))
    targets = [occurrence(i) for i = 1:10]
    extras = [occurrence(i) for i = 11:110]
    function synthetic(pc, hitpositions, extra; tagged = false)
        positions = collect(hitpositions)
        PointcutSuggestion(
            pc,
            repr(pc),
            targets[positions],
            AJ.Tools.MissedOccurrences(targets, positions),
            extra,
            tagged,
            "synthetic",
            JoinPointOccurrence[],
            nothing,
            AJ.Tools.AdviceCheckIssue[]
        )
    end
    saved(candidates) = PointcutSuggestions(
        Expr(:block),
        :target,
        targets,
        JoinPointOccurrence[],
        candidates,
        WeaveDiagnostic[],
        :ok,
        AJ.Tools.SUGGESTION_LIMITS,
        false,
        nothing,
        JoinPointOccurrence[],
        nothing,
        nothing,
        false
    )
    # A selects every target and 100 extras; B misses one target and has no extra.
    a = synthetic(PC(:call_function), 1:10, extras)
    b = synthetic(PC(:call_function; pattern = :f), 1:9, JoinPointOccurrence[])
    result = saved([a, b])
    @test (a.hit_count, a.missed_count, a.extra_count) == (10, 0, 100)
    @test (b.hit_count, b.missed_count, b.extra_count) == (9, 1, 0)
    plain = rank_suggestions(result)
    @test plain isa RankedSuggestions
    @test plain.status == :ok && plain.objective == :default
    @test plain.candidates == [a, b] && plain.suggestions === result
    limited = rank_suggestions(result; max_extra = 0, max_missed = 1)
    @test limited.candidates == [b] && limited.status == :ok
    @test limited.rejected.max_extra == 1 && limited.rejected.max_missed == 0
    @test limited.constraints.max_extra == 0 && limited.constraints.max_missed == 1
    # Ranking never changes the saved result, so other limits compare on it again.
    @test result.candidates == [a, b]
    @test rank_suggestions(result; max_missed = 0).candidates == [a]
    @test rank_suggestions(result; objective = :fewest_extra).candidates == [b, a]
    @test rank_suggestions(result; objective = :fewest_errors).candidates == [b, a]
    @test rank_suggestions(result; objective = :default).candidates == [a, b]

    # Constraints apply before the order: an empty result says which limits rejected.
    none = rank_suggestions(result; max_missed = 0, max_extra = 0)
    @test isempty(none.candidates) && none.status == :no_matching_candidate
    @test none.rejected == (
        allow_tags = 0,
        max_missed = 1,
        max_extra = 1,
        max_forbidden = 0,
        allow_unsupported_advice = 0
    )
    text = render_suggestions(none)
    @test occursin("No generated candidate satisfies", text)
    @test occursin("max_missed=1", text) && occursin("max_extra=1", text)
    @test occursin("XML occurrences", text)
    empty = rank_suggestions(saved(PointcutSuggestion[]); max_extra = 0)
    @test isempty(empty.candidates) && empty.status == :no_generated_candidates
    @test all(iszero, values(empty.rejected))

    # Tagged candidates can be excluded; the order is the same for any input order.
    t = synthetic(
        PC(:call_function) & Tagged(:target),
        1:10,
        JoinPointOccurrence[];
        tagged = true
    )
    tagged = saved([t, a, b])
    @test rank_suggestions(tagged; max_extra = 0).candidates == [t, b]
    untagged = rank_suggestions(tagged; max_extra = 0, allow_tags = false)
    @test untagged.candidates == [b] && untagged.rejected.allow_tags == 1
    for objective in (:default, :fewest_extra, :fewest_errors)
        expected = rank_suggestions(tagged; objective).candidates
        @test rank_suggestions(saved([b, a, t]); objective).candidates == expected
        @test rank_suggestions(saved([a, t, b]); objective).candidates == expected
        @test rank_suggestions(tagged; objective).candidates == expected
    end
    rendered = render_suggestions(untagged; limit = 1)
    @test occursin("objective=default", rendered) && occursin("allow_tags=false", rendered)
    @test occursin("kept 1 of 3", rendered)
    @test occursin(b.dsl, rendered) && !occursin(a.dsl * "\n", rendered)
    @test occursin(
        "Ranked Pointcut suggestions",
        sprint(show, MIME"text/plain"(), untagged)
    )

    @test_throws ArgumentError rank_suggestions(result; max_extra = -1)
    @test_throws ArgumentError rank_suggestions(result; max_missed = -1)
    @test_throws ArgumentError rank_suggestions(result; max_forbidden = -1)
    @test_throws ArgumentError rank_suggestions(result; objective = :unknown)
    @test_throws ArgumentError render_suggestions(limited; limit = -1)

    # Generated suggestions: ranking reads the stored evidence and selects nothing.
    code = Expr(
        :block,
        (:(@attr target f($i)) for i = 1:9)...,
        :(@attr target g(0)),
        (:(g($i)) for i = 1:100)...
    )
    calls = Ref(0)
    advice = @AdviceBefore(jp -> (calls[] += 1; :(() -> nothing)))
    context = prepare_inspection_context(code)
    generated = suggest_pointcuts(context; advices = advice)
    stats = selection_cache_stats(context)
    order = [c.dsl for c in generated.candidates]
    # By default the first tag-free candidate selects every target and 100 extras.
    tagfree = first(c for c in generated.candidates if !c.requires_tag)
    @test (tagfree.hit_count, tagfree.extra_count) == (10, 100)
    @test [c.dsl for c in rank_suggestions(generated).candidates] == order
    @test all(map(===, rank_suggestions(generated).candidates, generated.candidates))
    chosen = rank_suggestions(generated; max_extra = 0, max_missed = 1, allow_tags = false)
    @test !isempty(chosen.candidates)
    @test all(
        c ->
            c.hit_count == 9 &&
            c.missed_count == 1 &&
            c.extra_count == 0 &&
            !c.requires_tag,
        chosen.candidates
    )
    @test chosen.rejected.max_extra > 0 && chosen.rejected.allow_tags > 0
    @test [c.dsl for c in generated.candidates] == order
    @test selection_cache_stats(context) == stats
    @test calls[] == 0

    # Forbidden hits and unsupported Advice are further stored limits.
    negative = quote
        @attr target save_order(order)
        @attr avoid save_order(order, retries)
    end
    demoted = suggest_pointcuts(negative; negative_tag = :avoid)
    clean = rank_suggestions(demoted; max_forbidden = 0)
    @test all(c -> c.forbidden_count == 0, clean.candidates)
    @test clean.rejected.max_forbidden ==
          count(c -> c.forbidden_count > 0, demoted.candidates) >
          0
    @test occursin("forbidden", render_suggestions(clean))
    modules = quote
        @attr target module Orders end
    end
    after = suggest_pointcuts(modules; advices = @AdviceAfter(jp -> :(() -> nothing)))
    @test all(c -> c.advice_status == :unsupported, after.candidates)
    refused = rank_suggestions(after; allow_unsupported_advice = false)
    @test isempty(refused.candidates) && refused.status == :no_matching_candidate
    @test refused.rejected.allow_unsupported_advice == length(after.candidates)
    @test rank_suggestions(after).candidates == after.candidates
end

@testset "Ranking accepts limits larger than any occurrence count" begin
    result = suggest_pointcuts(:(@attr target f(1)))
    expected = rank_suggestions(result).candidates
    for limit in (big(typemax(Int)) + 1, typemax(UInt), big(10)^100),
        name in (:max_missed, :max_extra, :max_forbidden)

        ranked = rank_suggestions(result; NamedTuple{(name,)}((limit,))...)
        @test ranked.candidates == expected
        @test getproperty(ranked.constraints, name) === typemax(Int)
        @test getproperty(ranked.rejected, name) == 0
    end
    @test rank_suggestions(result; max_extra = UInt8(2)).constraints.max_extra === 2
    for name in (:max_missed, :max_extra, :max_forbidden)
        @test_throws ArgumentError rank_suggestions(
            result;
            NamedTuple{(name,)}((-big(10)^100,))...
        )
    end
end

function saved_ranking_fixture(pointcuts, dsls = repr.(pointcuts))
    empty_occurrences = JoinPointOccurrence[]
    candidates = [
        PointcutSuggestion(
            pc,
            dsl,
            empty_occurrences,
            AspectWeaver.Tools.MissedOccurrences(empty_occurrences, Int[]),
            empty_occurrences,
            false,
            "ranking fixture",
            JoinPointOccurrence[],
            nothing,
            AspectWeaver.Tools.AdviceCheckIssue[]
        ) for (pc, dsl) in zip(pointcuts, dsls)
    ]
    PointcutSuggestions(
        Expr(:block),
        :target,
        empty_occurrences,
        empty_occurrences,
        candidates,
        WeaveDiagnostic[],
        :ok,
        AspectWeaver.Tools.SUGGESTION_LIMITS,
        false,
        nothing,
        JoinPointOccurrence[],
        nothing,
        nothing,
        false
    )
end

@testset "Except complexity includes both operands when ranking" begin
    a, b, c = (PC(:call_function; pattern = name) for name in (:a, :b, :c))
    union = a | b
    difference = Except(union, c)
    result = saved_ranking_fixture([difference, union, a])
    for objective in (:default, :fewest_extra, :fewest_errors)
        @test getproperty.(rank_suggestions(result; objective).candidates, :pointcut) ==
              [a, union, difference]
    end
    @test getproperty.(result.candidates, :pointcut) == [difference, union, a]
end

struct RankingCountedPointcut <: Pointcut
    weight::Base.RefValue{Int}
    calls::Base.RefValue{Int}
end
AspectWeaver.Tools.suggestion_complexity(pc::RankingCountedPointcut) =
    (pc.calls[] += 1; pc.weight[])

@testset "Ranking computes each key once and preserves equal-key order" begin
    calls = Ref(0)
    weights = [Ref(mod1(i, 3)) for i = 1:24]
    pcs = [RankingCountedPointcut(weight, calls) for weight in weights]
    result = saved_ranking_fixture(pcs, fill("same", length(pcs)))
    original = copy(result.candidates)
    expected = original[sortperm(getindex.(weights))]
    for objective in (:default, :fewest_extra, :fewest_errors)
        calls[] = 0
        ranked = rank_suggestions(result; objective)
        @test calls[] == length(pcs)
        @test all(map(===, ranked.candidates, expected))
        @test all(map(===, result.candidates, original))
    end
    weights[end][] = 0
    calls[] = 0
    @test first(rank_suggestions(result).candidates) === original[end]
    @test calls[] == length(pcs)
end


@testset "Suggestion scope links preserve strict ancestry, order and duplicates" begin
    T = AspectWeaver.Tools
    E = AspectWeaver.Weaving.EzXML
    doc = E.parsexml("""
        <module name="Root" _ajid="1">
          <function name="same" _ajid="2">
            <module name="Inner" bare="" _ajid="3">
              <function name="same" _ajid="4">
                <function><call><call _ajid="5"/><call _ajid="6"/></call></function>
              </function>
            </module>
          </function>
        </module>
        """)
    root = E.root(doc)
    paths = Dict{Ptr{E._Node}, Tuple}()
    links = Dict{Ptr{E._Node}, Union{Nothing, E.Node}}()
    expected = [
        (:function, :same),
        (:module, false, (:Root, :Inner)),
        (:function, :same),
        (:module, true, (:Root,))
    ]
    for id in ("5", "6", "5")
        node = only(E.findall("//*[@_ajid='$id']", root))
        @test first.(T.suggestion_scopes(node, paths, links)) == expected
        @test repr.(last.(T.suggestion_scopes(node, paths, links))) ==
              repr.(last.(T.suggestion_scopes(node)))
    end
    selected_scope = only(E.findall("//*[@_ajid='4']", root))
    @test first.(T.suggestion_scopes(selected_scope, paths, links)) == expected[2:end]
    other =
        E.parsexml("<function name=\"other\" _ajid=\"1\"><call _ajid=\"2\"/></function>")
    @test first.(T.suggestion_scopes(only(E.findall("//call", E.root(other))))) ==
          [(:function, :other)]
    function nested_targets(depth)
        code = Expr(:block, [:(@attr target f(1)) for _ = 1:12]...)
        for _ = 1:depth
            code = Expr(:call, :identity, code)
        end
        code
    end
    function summaries(source)
        result = suggest_pointcuts(source)
        @test length(result.targets) == 12
        @test isempty(result.unsupported_targets)
        @test all(c -> !occursin("Within(", c.dsl), result.candidates)
        sort([(c.dsl, c.hit_count, c.missed_count) for c in result.candidates]; by = first)
    end
    @test summaries(nested_targets(0)) == summaries(nested_targets(128))
    code = :(@attr target f())
    for i = 1:6
        code = Expr(:function, Expr(:call, Symbol(:scope_, i)), Expr(:block, code))
    end
    index = AspectWeaver.Weaving.structure_index(code)
    selected = only(
        AspectWeaver.Weaving.selected_nodes!(
            index,
            PC(:call_function; pattern = :f),
            Dict{Any, Vector{E.Node}}()
        )
    )
    @test first.(T.suggestion_scopes(selected)) ==
          [(:function, Symbol(:scope_, i)) for i = 1:4]

    depth = 64
    chain = :(f())
    for i = depth:-1:1
        chain = Expr(:module, isodd(i), Symbol(:M, i), Expr(:block, chain))
    end
    deepest = only(E.findall("//call", AspectWeaver.Weaving.structure_index(chain).doc))
    deep_paths = Dict{Ptr{E._Node}, Tuple}()
    scopes = T.suggestion_scopes(deepest, deep_paths)
    @test [key[3] for (key, _) in scopes] == [Tuple(Symbol(:M, i) for i = 1:j) for j = depth:-1:(depth-3)]
    # Only the requested modules are held, not the whole chain of prefixes.
    @test length(deep_paths) == 4
    @test sum(length, values(deep_paths)) == 4depth - 6
    # A requested outer module reuses its known path, in either order of requests.
    @test first.(T.suggestion_scopes(deepest, deep_paths)) == first.(scopes)
end

@testset "Module paths keep sibling modules, bare modules and function scopes apart" begin
    source = quote
        module A
        baremodule B
        f() = @attr target g(1)
        end
        module B
        f() = @attr target g(2)
        end
        end
    end
    context = prepare_inspection_context(source)
    result = suggest_pointcuts(context)
    @test length(result.targets) == 2
    @test isempty(result.unsupported_targets)
    @test [c.dsl for c in result.candidates] == [c.dsl for c in suggest_pointcuts(context).candidates]
    @test count(c -> occursin("ModulePath((:A, :B))", c.dsl), result.candidates) >= 2
end

@testset "Missed occurrence summaries read no elements" begin
    T = AspectWeaver.Tools
    for n in (0, 1, 10000), excluded in (false, true)
        targets = Vector{JoinPointOccurrence}(undef, n)
        positions = excluded ? Int[] : collect(1:n)
        missed = T.MissedOccurrences(targets, positions, excluded)
        materialized = Vector{JoinPointOccurrence}(undef, n)
        for options in (
            (),
            (:compact => true,),
            (:typeinfo => Vector{JoinPointOccurrence},),
            (:limit => true,)
        )
            actual = sprint(summary, missed; context = options)
            @test actual == sprint(summary, materialized; context = options)
        end
    end
end


@testset "Missed occurrence display matches vectors without materialization" begin
    T = AspectWeaver.Tools
    targets = select_joinpoints(
        Expr(:block, [:(identity($i)) for i = 1:64]...),
        PC(:call_function)
    ).occurrences
    for hits in (Int[], [1], collect(1:2:64), collect(1:63), collect(1:64))
        missed = T.MissedOccurrences(targets, hits)
        values = collect(missed)
        for options in (
            (),
            (:compact => true,),
            (:typeinfo => Vector{JoinPointOccurrence},),
            (:limit => true,),
            (:limit => true, :displaysize => (10, 60))
        )
            @test sprint(show, missed; context = options) ==
                  sprint(show, values; context = options)
            @test sprint(show, MIME"text/plain"(), missed; context = options) ==
                  sprint(show, MIME"text/plain"(), values; context = options)
        end
    end
    # Only the displayed ends are initialized: a limited display must not read the middle.
    sparse = Vector{JoinPointOccurrence}(undef, 10000)
    fill!(Base.view(sparse, 1:10), first(targets))
    fill!(Base.view(sparse, (length(sparse)-9):length(sparse)), last(targets))
    missed_view = T.MissedOccurrences(sparse, Int[])
    @test sprint(show, missed_view; context = :limit => true) ==
          sprint(show, sparse; context = :limit => true)
    @test sprint(
        show,
        MIME"text/plain"(),
        missed_view;
        context = (:limit => true, :displaysize => (10, 60))
    ) == sprint(
        show,
        MIME"text/plain"(),
        sparse;
        context = (:limit => true, :displaysize => (10, 60))
    )
end

@testset "Suggested signatures obey the restricted DSL" begin
    source = quote
        module CandidateScope
        @attr target accept(x::(@NamedTuple{a::Int})) = x.a
        @attr target custom(x::(@custom_type())) = x
        @attr target ordinary(x::Vector{Int}) = x
        accept(x::Int) = x
        end
    end
    saved = deepcopy(source)
    result = suggest_pointcuts(source)
    @test source == saved
    @test result.status == :ok
    @test isempty(result.unsupported_targets)
    @test !isempty(result.candidates)
    @test any(c -> occursin("Vector{Int}", c.dsl), result.candidates)
    @test any(c -> occursin("Within(", c.dsl), result.candidates)
    @test any(c -> c.requires_tag, result.candidates)
    @test all(
        c -> !occursin("@NamedTuple", c.dsl) && !occursin("@custom_type", c.dsl),
        result.candidates
    )
    signature(o) = (
        o.path,
        o.kind,
        o.expression_type,
        o.location.position,
        o.location.file,
        o.location.line
    )
    for candidate in result.candidates
        parsed = parse_pointcut(candidate.dsl)
        @test repr(parsed) == candidate.dsl
        selected = select_joinpoints(source, parsed).occurrences
        stored = sort([candidate.hits; candidate.extra]; by = o -> o.id)
        @test signature.(selected) == signature.(stored)
    end
end

@testset "Suggested signature ASTs are independent of their context and other results" begin
    typed(result) = only(
        filter(result.candidates) do candidate
            pc = candidate.pointcut
            pc isa AspectWeaver.PointcutExecutionFunction &&
                pc.pattern === :f &&
                pc.args !== nothing
        end
    )
    function change_int!(ex)
        ex isa Expr || return
        for i in eachindex(ex.args)
            ex.args[i] === :Int ? (ex.args[i] = :Float64) : change_int!(ex.args[i])
        end
    end
    for annotation in
        (:(Vector{Int}), :(Dict{Symbol, Vector{Int}}), :(Union{Nothing, Vector{Int}}))
        source = Expr(
            :macrocall,
            Symbol("@attr"),
            LineNumberNode(1),
            :target,
            Expr(:(=), Expr(:call, :f, Expr(:(::), :x, annotation)), :x)
        )
        context = prepare_inspection_context(source)
        input = context.selection_input
        first = suggest_pointcuts(context)
        second = suggest_pointcuts(context)
        baseline = [(c.dsl, length(c.hits)) for c in second.candidates]
        @test length(typed(first).hits) == 1
        @test typed(first).pointcut.args[1].type !== typed(second).pointcut.args[1].type
        change_int!(typed(first).pointcut.args[1].type)
        @test repr(typed(first).pointcut) != typed(first).dsl
        @test all(c -> repr(c.pointcut) == c.dsl, second.candidates)
        @test [(c.dsl, length(c.hits)) for c in second.candidates] == baseline
        for clear in (false, true)
            clear && clear_selection_cache!(context)
            fresh = suggest_pointcuts(context)
            @test [(c.dsl, length(c.hits)) for c in fresh.candidates] == baseline
            @test length(select_joinpoints(context, typed(second).pointcut).occurrences) ==
                  1
            @test context.selection_input == input
        end
    end
end
@testset "Occurrence examples: full-index membership and scoring" begin
    T = AspectWeaver.Tools
    key = T.suggestion_place
    code = quote
        g(1)
        r[]
        true && f(2)
        h(x = 1) = x
    end
    saved = deepcopy(code)
    context = prepare_inspection_context(code)
    prepared = context.selection_input
    base = PC(:call_function)
    optional =
        (PC(:reference_array; index_count = 0), PC(:short_circuit), PC(:default_argument))
    singles = [only(select_joinpoints(context, pc).occurrences) for pc in optional]
    @test length(unique(getproperty.(singles, :id))) == 1
    collisioncontext = prepare_inspection_context(quote
        g(1)
        r[]
        true && false
        h(x = 1) = x
    end)
    collisions =
        [only(select_joinpoints(collisioncontext, pc).occurrences) for pc in optional]
    @test getproperty.(collisions, :id) == [3, 3, 3]
    collisionresult = suggest_pointcuts(collisioncontext, collisions)
    @test sort(getproperty.(collisionresult.targets, :id)) == [3, 4, 5]
    @test length(unique(key.(singles))) == 3
    fullpc = foldl(|, optional; init = base)
    fullindex, queries = T.context_index(context, fullpc)
    fullnodes = T.selected_nodes!(fullindex, "//*[@_ajid]", queries)
    full = T.inspection_occurrences(fullindex, fullnodes)
    canonical = suggest_pointcuts(context, singles)
    @test length(unique(getproperty.(canonical.targets, :id))) == 3
    # Every optional-index combination contributes its available occurrences.
    for flags in Iterators.product((false, true), (false, true), (false, true))
        pc = base
        for i = 1:3
            flags[i] && (pc = pc | optional[i])
        end
        incoming = select_joinpoints(context, pc).occurrences
        before = deepcopy(incoming)
        result = suggest_pointcuts(context, reverse([incoming; incoming]))
        wanted = Set(key.(incoming))
        @test key.(result.targets) == [key(o) for o in full if key(o) in wanted]
        @test all(
            o ->
                o.location.attributes ==
                before[findfirst(x -> key(x)==key(o), before)].location.attributes,
            incoming
        )
        @test result.tag === result.negative_tag === nothing
        @test result.separable === nothing
        @test all(c -> !c.requires_tag && !occursin("Tagged", c.dsl), result.candidates)
        for candidate in result.candidates
            selected = T.inspection_occurrences(
                fullindex,
                T.suggestion_nodes!(
                    fullindex,
                    candidate.pointcut,
                    queries,
                    T.DocumentRanks(fullindex)
                )
            )
            @test key.(candidate.hits) == [key(o) for o in selected if key(o) in wanted]
            @test key.(candidate.extra) == [key(o) for o in selected if !(key(o) in wanted)]
            @test key.(candidate.missed) ==
                  [key(o) for o in result.targets if !(key(o) in Set(key.(selected)))]
            @test isempty(candidate.forbidden_hits)
            @test repr(parse_pointcut(candidate.dsl)) == candidate.dsl
        end
    end
    baseobjects = select_joinpoints(context, base).occurrences
    @test any(o -> o.path != only(x.path for x in full if key(x)==key(o)), baseobjects)
    result = suggest_pointcuts(
        context,
        [first(baseobjects)];
        negatives = [last(baseobjects), last(baseobjects)]
    )
    @test length(result.negatives) == 1
    @test result.separable isa Bool
    @test occursin("explicitly supplied", render_suggestions(result))
    @test occursin("forbidden |", render_suggestions(result))
    for candidate in result.candidates
        selected = T.inspection_occurrences(
            fullindex,
            T.suggestion_nodes!(
                fullindex,
                candidate.pointcut,
                queries,
                T.DocumentRanks(fullindex)
            )
        )
        @test key.(candidate.forbidden_hits) ==
              [key(o) for o in selected if key(o)==key(last(baseobjects))]
    end
    @test_throws ArgumentError suggest_pointcuts(
        context,
        [first(baseobjects)];
        negatives = [first(baseobjects)]
    )
    @test_throws ArgumentError suggest_pointcuts(
        context,
        [first(singles)];
        negatives = [only(o for o in full if key(o)==key(first(singles)))]
    )
    emptyresult =
        suggest_pointcuts(context, JoinPointOccurrence[]; negatives = [first(singles)])
    @test emptyresult.status == :missing_targets && isempty(emptyresult.candidates)
    @test occursin("No target occurrences", render_suggestions(emptyresult))
    o = first(baseobjects)
    unknown = JoinPointOccurrence(
        o.id,
        o.path,
        o.kind,
        o.expression_type,
        T.JoinPointLocation(
            (9999,),
            o.location.file,
            o.location.line,
            copy(o.location.attributes)
        )
    )
    @test_throws ArgumentError suggest_pointcuts(context, [unknown])
    @test_throws ArgumentError suggest_pointcuts(
        context,
        JoinPointOccurrence[];
        negatives = [unknown]
    )
    for bad in (
        JoinPointOccurrence(o.id, o.path, :unknown, o.expression_type, o.location),
        JoinPointOccurrence(o.id, o.path, o.kind, Int, o.location),
        JoinPointOccurrence(
            o.id,
            o.path,
            o.kind,
            o.expression_type,
            T.JoinPointLocation(
                o.location.position,
                "foreign",
                o.location.line,
                copy(o.location.attributes)
            )
        )
    )
        @test_throws ArgumentError suggest_pointcuts(context, [bad])
    end
    # Real indexes give distinct kind/type/place keys. A helper fixture explicitly
    # duplicates a key to exercise the otherwise unrepresentable ambiguity branch.
    @test_throws ArgumentError T.resolve_suggestion_nodes([o], [o, o], [:first, :second])
    @test T.resolve_suggestion_nodes([o, o], [o], [:first]) == [:first]
    for bad in (1, true, o, [1], [true], select_joinpoints(context, base), (o,), fullindex)
        @test_throws MethodError suggest_pointcuts(context, bad)
    end
    @test_throws MethodError suggest_pointcuts(context, [o]; tag = :target)
    @test_throws MethodError suggest_pointcuts(context, [o]; negative_tag = :avoid)
    @test_throws TypeError suggest_pointcuts(context, [o]; negatives = [1])
    @test code == saved && context.selection_input == prepared
    @test context.rawinput == code
    @test fieldcount(PointcutSuggestions) == 14
    fields = [getfield(result, i) for i = 1:14]
    @test PointcutSuggestions(fields...).tag === nothing
    # Equal public values cannot prove provenance, even for different arguments.
    a = prepare_inspection_context(:(f(1)))
    b = prepare_inspection_context(:(f(999)))
    oa = only(select_joinpoints(a, base).occurrences)
    ob = only(select_joinpoints(b, base).occurrences)
    @test all(getfield(oa, i)==getfield(ob, i) for i = 1:4)
    @test key(oa)==key(ob) && oa.location.attributes==ob.location.attributes
    @test key(only(suggest_pointcuts(a, [ob]).targets)) == key(oa)
    macrocontext = prepare_inspection_context(:(@unknown_macro f()))
    mi, mq = T.context_index(macrocontext, fullpc)
    macros = T.inspection_occurrences(mi, T.selected_nodes!(mi, "//macrocall[@_ajid]", mq))
    @test !isempty(macros)
    unsupported = suggest_pointcuts(macrocontext, macros)
    @test unsupported.status == :unsupported_targets
    @test length(unsupported.unsupported_targets)==length(macros)
    @test isempty(unsupported.candidates)

    body = Ref(0)
    advice = Ref(0)
    introduction = Ref(0)
    inert = prepare_inspection_context(:(f($(body)[] += 1)))
    inerttargets = select_joinpoints(inert, base).occurrences
    trace = @AdviceBefore(jp -> (advice[] += 1; :nothing))
    unused = Introduction(PC(:struct), jp -> (introduction[] += 1; :nothing))
    inertbefore = repr(inert.selection_input)
    suggest_pointcuts(inert, inerttargets; advices = trace)
    @test (body[], advice[], introduction[]) == (0, 0, 0)
    @test repr(inert.selection_input) == inertbefore
end

@testset "Negative lexical scopes can be excluded with opt-in Except candidates" begin
    base = PC(:call_function; pattern = :f, argc = 1)
    toplevel = "/call[@name='f'][@argc='1']"
    occurrences(context, pc = base) = select_joinpoints(context, pc).occurrences
    exact(result) = filter(
        c ->
            !c.requires_tag &&
            c.missed_count == 0 &&
            c.extra_count == 0 &&
            c.forbidden_count == 0,
        result.candidates
    )
    dsls(result) = [c.dsl for c in result.candidates]
    excepting(result) = filter(c -> c.pointcut isa ExceptPointcut, result.candidates)

    fixture = quote
        f(x) = x
        suppressed() = f(2)
        f(1)
    end
    saved = deepcopy(fixture)
    context = prepare_inspection_context(fixture)
    positive = only(o for o in occurrences(context) if o.path == toplevel)
    negative = only(o for o in occurrences(context) if o.path != toplevel)
    plain = suggest_pointcuts(context, [positive]; negatives = [negative])
    @test length(plain.candidates) == 4
    @test plain.separable === false
    @test !plain.negative_scope_truncated
    @test plain.generation_limits.negative_scope_candidates == 32
    off = suggest_pointcuts(
        context,
        [positive];
        negatives = [negative],
        negative_scope_exclusions = false
    )
    @test dsls(off) == dsls(plain)

    result = suggest_pointcuts(
        context,
        [positive];
        negatives = [negative],
        negative_scope_exclusions = true
    )
    @test length(result.candidates) == 5
    @test result.separable === true
    @test !result.negative_scope_truncated
    @test Set(dsls(plain)) < Set(dsls(result))
    best = only(exact(result))
    @test first(result.candidates) === best
    @test best.pointcut == ExceptPointcut(
        base,
        base & Within(PC(:execution_function; pattern = :suppressed))
    )
    @test best.hit_count == 1 && best.advice_status === nothing
    @test repr(parse_pointcut(best.dsl)) == best.dsl
    roundtrip = occurrences(context, parse_pointcut(best.dsl))
    @test [o.location.position for o in roundtrip] == [positive.location.position]
    # Every other candidate is still scored on the negative.
    for c in result.candidates
        c === best && continue
        @test c.forbidden_count == 1 && c.extra_count == 1
    end

    # The generated Pointcut applies to another input and weaves once.
    other = quote
        const LOG = Int[]
        f(x) = x + 10
        suppressed() = f(2) + f(3)
        top = f(1)
        value = suppressed()
        (top, value)
    end
    selected = occurrences(prepare_inspection_context(other), best.pointcut)
    @test length(selected) == 1 && !occursin("function", only(selected).path)
    before = @AdviceBefore(jp -> :(() -> push!(LOG, 1)))
    mod = Module(:NegativeScopeWeave)
    Core.eval(mod, :(using AspectWeaver))
    @test Core.eval(mod, weave(other, [Aspect(best.pointcut, before)])) == (11, 25)
    @test mod.LOG == [1]
    @test Core.eval(Module(:NegativeScopeUnwoven), other) == (11, 25)

    checked = suggest_pointcuts(
        context,
        [positive];
        negatives = [negative],
        negative_scope_exclusions = true,
        advices = before
    )
    @test dsls(checked) == dsls(result)
    @test all(c -> c.advice_status == :static_check_passed, checked.candidates)
    ranked = rank_suggestions(result; max_forbidden = 0)
    @test only(ranked.candidates).dsl == best.dsl
    @test occursin("Except(", render_suggestions(result))
    @test !occursin("negative_scope_truncated", render_suggestions(result))
    @test fixture == saved

    # A target in the negative's scope is excluded with it, so nothing separates.
    sharedscope = prepare_inspection_context(quote
        f(x) = x
        suppressed() = (f(1); f(2))
    end)
    inscope = occurrences(sharedscope)
    @test length(inscope) == 2
    shared = suggest_pointcuts(
        sharedscope,
        [first(inscope)];
        negatives = [last(inscope)],
        negative_scope_exclusions = true
    )
    @test shared.separable === false
    @test isempty(exact(shared))
    excluding = only(excepting(shared))
    @test excluding.missed_count == 1 && excluding.hit_count == 0
    @test excluding.forbidden_count == 0

    # No negatives, an unsupported kind, no named function, a module scope, and a
    # call whose base has no target add nothing.
    nonegatives = suggest_pointcuts(context, [positive]; negative_scope_exclusions = true)
    @test dsls(nonegatives) == dsls(suggest_pointcuts(context, [positive]))
    @test nonegatives.separable === nothing && !nonegatives.negative_scope_truncated
    mixed = prepare_inspection_context(quote
        f(x) = x
        suppressed() = (y = 1; g(2))
        f(1)
        f(3)
        module Inner
        f(4)
        end
    end)
    mixedcalls = occurrences(mixed)
    @test length(mixedcalls) == 3
    mixedpositive, toplevelnegative, modulenegative = mixedcalls
    unsupported = only(occurrences(mixed, PC(:assignment; pattern = :y)))
    unseeded = only(occurrences(mixed, PC(:call_function; pattern = :g)))
    for negative in (unsupported, unseeded, toplevelnegative, modulenegative)
        none = suggest_pointcuts(
            mixed,
            [mixedpositive];
            negatives = [negative],
            negative_scope_exclusions = true
        )
        default = suggest_pointcuts(mixed, [mixedpositive]; negatives = [negative])
        @test dsls(none) == dsls(default)
        @test none.separable === default.separable && !none.negative_scope_truncated
    end

    # Duplicate negatives count once, and an overlap still throws.
    duplicated = suggest_pointcuts(
        context,
        [positive];
        negatives = [negative, negative],
        negative_scope_exclusions = true
    )
    @test dsls(duplicated) == dsls(result) && length(duplicated.negatives) == 1
    @test_throws ArgumentError suggest_pointcuts(
        context,
        [positive];
        negatives = [positive],
        negative_scope_exclusions = true
    )
    @test_throws TypeError suggest_pointcuts(
        context,
        [positive];
        negative_scope_exclusions = 1
    )
    @test_throws MethodError suggest_pointcuts(fixture; negative_scope_exclusions = true)

    # Several scopes give one candidate that excludes all and one for each scope.
    many(n) =
        Expr(:block, :(f(x) = x), (:($(Symbol("s", i))() = f(2)) for i = 1:n)..., :(f(1)))
    twocontext = prepare_inspection_context(many(2))
    twoall = occurrences(twocontext)
    twopositive = only(o for o in twoall if o.path == toplevel)
    two = suggest_pointcuts(
        twocontext,
        [twopositive];
        negatives = [o for o in twoall if o != twopositive],
        negative_scope_exclusions = true
    )
    @test length(excepting(two)) == 3
    @test two.separable === true && !two.negative_scope_truncated
    @test length(exact(two)) == 1 && occursin("|", only(exact(two)).dsl)
    @test count(c -> c.forbidden_count == 1, excepting(two)) == 2

    # The limit keeps the all-scope candidate and is readable from the result.
    scopes = 40
    limitcontext = prepare_inspection_context(many(scopes))
    limitall = occurrences(limitcontext)
    limitpositive = only(o for o in limitall if o.path == toplevel)
    limitnegatives = [o for o in limitall if o != limitpositive]
    limited = suggest_pointcuts(
        limitcontext,
        [limitpositive];
        negatives = limitnegatives,
        negative_scope_exclusions = true
    )
    @test length(excepting(limited)) == limited.generation_limits.negative_scope_candidates
    @test length(excepting(limited)) == 32
    @test limited.negative_scope_truncated
    @test occursin("negative_scope_truncated=true", render_suggestions(limited; limit = 0))
    @test limited.separable === true && length(exact(limited)) == 1
    # Scoring covers every target and negative, also for the added candidates.
    @test length(limited.negatives) == scopes
    @test all(c -> c.hit_count + c.missed_count == 1, limited.candidates)
    @test count(c -> c.forbidden_count == scopes - 1, excepting(limited)) == 31
    exactly = suggest_pointcuts(
        limitcontext,
        [limitpositive];
        negatives = limitnegatives[1:31],
        negative_scope_exclusions = true
    )
    @test length(excepting(exactly)) == 32 && !exactly.negative_scope_truncated

    # Tag mode and the generators stay as they were.
    tagged = quote
        @attr target f(1)
        @attr avoid f(2)
    end
    taggedbefore = deepcopy(tagged)
    tagresult = suggest_pointcuts(tagged; negative_tag = :avoid)
    @test !tagresult.negative_scope_truncated && isempty(excepting(tagresult))
    @test tagged == taggedbefore
    ran = Ref(0)
    guarded = prepare_inspection_context(:(suppressed() = f(2); f(1)))
    guardedall = occurrences(guarded)
    suggest_pointcuts(
        guarded,
        [last(guardedall)];
        negatives = [first(guardedall)],
        negative_scope_exclusions = true,
        advices = @AdviceBefore(jp -> (ran[] += 1; :(() -> nothing)))
    )
    @test ran[] == 0
end

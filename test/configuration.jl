using Logging

@testset "Configuration fails before registration" begin
    for prefix in (nothing, Symbol("")), suffix in (nothing, Symbol(""))
        scope = Module(gensym(:InvalidConfig))
        before = names(scope; all = true)
        @test_throws ArgumentError setupasp(
            Aspect[];
            scope,
            config = AspConfig(
                preserve_module = true,
                newname_prefix = prefix,
                newname_suffix = suffix
            )
        )
        @test names(scope; all = true) == before
        @test !isdefined(scope, :asp_code_nr)
    end
    for config in (
        AspConfig(),
        AspConfig(newname_prefix = Symbol("")),
        AspConfig(preserve_module = true, newname_prefix = :New),
        AspConfig(preserve_module = true, newname_suffix = :New)
    )
        scope = Module(gensym(:ValidConfig))
        setupasp(Aspect[]; scope, config)
        @test Base.invokelatest(isdefined, scope, :asp_code_nr)
    end
    @test !AspConfig().debug_print_generated_syntax_tree
    for debug in (false, true)
        logger = Test.TestLogger()
        with_logger(logger) do
            public_weave(
                :(x=1);
                config = AspConfig(debug_print_generated_syntax_tree = debug)
            )
        end
        @test any(log -> log.message == "Generated Code", logger.logs) == debug
    end
    code = "using Logging; logger=ConsoleLogger(IOBuffer()); global_logger(logger); using AspectWeaver; @assert global_logger() === logger"
    @test child_succeeded(
        run_child(
            `$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) -e $code`
        )
    )
end

# Aspect vectors whose first index is `offset`, without other array packages.
struct OffsetAspectVector{T} <: AbstractVector{T}
    v::Vector{T}
    offset::Int
end
Base.size(z::OffsetAspectVector) = size(z.v)
Base.axes(z::OffsetAspectVector) =
    (Base.IdentityUnitRange(z.offset:(z.offset+length(z.v)-1)),)
Base.getindex(z::OffsetAspectVector, i::Int) = z.v[i-z.offset+1]
Base.setindex!(z::OffsetAspectVector, x, i::Int) = (z.v[i-z.offset+1] = x)

# Number generated symbols by first appearance so separate weaves compare equal.
function numbered_gensyms(ex, names = Dict{Symbol, Symbol}())
    if ex isa Symbol && startswith(string(ex), "##")
        get!(() -> Symbol("gensym", length(names)), names, ex)
    elseif ex isa Expr
        Expr(ex.head, (numbered_gensyms(arg, names) for arg in ex.args)...)
    else
        ex
    end
end
same_weave(x, y) = numbered_gensyms(x) == numbered_gensyms(y)
selection_indices(preview) =
    [(s.aspect_index, s.registration_index) for s in something(preview.selections, ())]

@testset "Aspect vectors with other first indices match a Vector" begin
    a = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBefore(jp -> :(() -> nothing));
        name = :a
    )
    b = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceAfter(jp -> :(_ -> nothing));
        name = :b
    )
    c = Aspect(PC(:call_function; pattern = :missing), @AdviceNothing(); name = :c)
    replacement = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceAfter(jp -> :(_ -> 1));
        name = :a
    )
    plain = [a, b, c]
    ex = :(identity(1))
    for offset in (0, -2, 5), precedence in (Pair{Symbol, Symbol}[], [:b=>:a])
        shifted = OffsetAspectVector(copy(plain), offset)
        @test same_weave(
            weave(ex, shifted; sym_prefix = :p, precedence),
            weave(ex, plain; sym_prefix = :p, precedence)
        )
        for detail in (:full, :generated, :summary)
            expected = preview_weave(ex, plain; sym_prefix = :p, precedence, detail)
            actual = preview_weave(ex, shifted; sym_prefix = :p, precedence, detail)
            @test actual.summary == expected.summary
            @test isnothing(expected.after) || same_weave(actual.after, expected.after)
            if detail === :full
                @test selection_indices(actual) == selection_indices(expected)
                @test !isempty(actual.selections)
            end
        end
        context = prepare_inspection_context(ex)
        for detail in (:full, :summary)
            expected = preview_weave(context, plain; sym_prefix = :p, precedence, detail)
            actual = preview_weave(context, shifted; sym_prefix = :p, precedence, detail)
            @test actual.summary == expected.summary
            @test selection_indices(actual) == selection_indices(expected)
        end
        snapshot = inspect_aspects(shifted; sym_prefix = :p, precedence)
        expected = inspect_aspects(plain; sym_prefix = :p, precedence)
        @test snapshot.aspects == expected.aspects
        @test snapshot.order == expected.order
        @test snapshot.registration_indices == expected.registration_indices
        kept = filter_aspects(x -> x.name !== :c, snapshot)
        @test kept.aspects == [a, b] &&
              kept.order == filter_aspects(x -> x.name !== :c, expected).order
        reordered = reorder_aspects(snapshot, [3, 2, 1])
        @test reordered.order == reorder_aspects(expected, [3, 2, 1]).order
        @test reordered.registration_indices == [3, 2, 1]
        @test same_weave(weave(ex, snapshot), weave(ex, expected))
        @test preview_weave(ex, snapshot).summary == preview_weave(ex, expected).summary
    end

    config = AspConfig(preserve_linenumbernodes = true)
    transforms = map((copy(plain), OffsetAspectVector(copy(plain), 0))) do aspects
        scope = Module(gensym(:OffsetAspects))
        setupasp(aspects; config, scope, sym_prefix = :p, precedence = [:b=>:a])
        transform() = Base.invokelatest(() -> scope.asp_code_nr(ex))
        before = transform()
        # The registration keeps the live array; later replacements take effect.
        aspects[firstindex(aspects)] = replacement
        after = transform()
        (; before, after, snapshot = inspect_aspects(scope))
    end
    expected, actual = transforms
    @test same_weave(actual.before, expected.before)
    @test same_weave(actual.after, expected.after)
    @test !same_weave(actual.before, actual.after)
    @test actual.snapshot.aspects == expected.snapshot.aspects == [replacement, b, c]
    @test actual.snapshot.order == expected.snapshot.order
end

@testset "filter_aspects projects precedence onto kept Aspects" begin
    named(name) = Aspect(PC(:call_function; pattern = name), @AdviceNothing(); name = name)
    c, b, a, d = named(:c), named(:b), named(:a), named(:d)
    # Registration order runs against precedence so the projection is visible.
    snapshot = inspect_aspects([c, b, a, d]; precedence = [:a=>:b, :b=>:c])
    @test snapshot.order == [3, 2, 1, 4]
    drop_b(aspect) = aspect.name != :b
    # The default still revalidates the original constraints.
    @test_throws ArgumentError filter_aspects(drop_b, snapshot)
    projected = filter_aspects(drop_b, snapshot; precedence = :project)
    @test projected.aspects == [c, a, d]
    @test projected.precedence == [:a=>:c]
    @test projected.order == [2, 1, 3]
    @test projected.registration_indices == [1, 3, 4]
    @test snapshot.precedence == [:a=>:b, :b=>:c] && length(snapshot.aspects) == 4
    # Kept constraints are reused as they are and the search stops at kept nodes.
    full = filter_aspects(_ -> true, snapshot; precedence = :project)
    @test full.precedence == snapshot.precedence && full.order == snapshot.order
    # Paths through several removed Aspects collapse to one edge without duplicates.
    x, y = named(:x), named(:y)
    chain = inspect_aspects(
        [c, x, y, a];
        precedence = [:a=>:x, :a=>:y, :x=>:y, :y=>:c, :x=>:c, :a=>:x]
    )
    kept = filter_aspects(aspect -> aspect.name in (:a, :c), chain; precedence = :project)
    @test kept.precedence == [:a=>:c] && kept.order == [2, 1]
    # Aspects with no path between them keep the registration-position rule.
    split = inspect_aspects([d, b, c, a]; precedence = [:a=>:b, :b=>:c])
    rest = filter_aspects(drop_b, split; precedence = :project)
    @test rest.precedence == [:a=>:c] && rest.order == [1, 3, 2]
    @test isempty(
        filter_aspects(drop_b, inspect_aspects([c, b, a]); precedence = :project).precedence
    )
    unnamed = Aspect(PC(:call_function; pattern = :identity), @AdviceNothing())
    mixed = inspect_aspects([unnamed, c, b, a]; precedence = [:a=>:b, :b=>:c])
    withunnamed = filter_aspects(drop_b, mixed; precedence = :project)
    @test withunnamed.aspects == [unnamed, c, a] && withunnamed.order == [1, 3, 2]
    # A removed source with no kept predecessor leaves only the kept constraints.
    @test filter_aspects(x -> x.name != :a, snapshot; precedence = :project).precedence ==
          [:b=>:c]
    @test_throws ArgumentError filter_aspects(drop_b, snapshot; precedence = :other)
    # reconfigure keeps the projected constraints and accepts no projection mode.
    @test reconfigure(projected).precedence == [:a=>:c]
    @test reconfigure(projected).order == projected.order
    @test_throws ArgumentError reconfigure(projected; precedence = :project)
    @test_throws ArgumentError reorder_aspects(projected, [1, 2, 3]; precedence = :project)
end

@testset "A renamed module must not take another module's name" begin
    input = Expr(:block, :(module A
    f() = :A
    end), :(module W_A
    f() = :W_A
    end))
    for preserve in (false, true)
        config = AspConfig(; preserve_module = preserve, newname_prefix = :W_)
        @test_throws ArgumentError weave(input, Aspect[]; config)
    end
    # Distinct names weave.
    scope = Module(gensym(:Renamed))
    Core.eval(
        scope,
        weave(
            input,
            Aspect[];
            config = AspConfig(preserve_module = true, newname_suffix = :_w)
        )
    )
    @test Core.eval(scope, :((A.f(), A_w.f(), W_A.f(), W_A_w.f()))) == (:A, :A, :W_A, :W_A)
end

@testset "A rename that keeps the name is not a collision" begin
    input = Expr(:block, :(module A
    f() = :A
    end), :(A.f()))
    for config in (
        AspConfig(newname_prefix = Symbol("")),
        AspConfig(newname_suffix = Symbol("")),
        AspConfig(newname_prefix = Symbol(""), newname_suffix = Symbol(""))
    )
        @test Core.eval(Module(gensym(:SameName)), weave(input, Aspect[]; config)) == :A
    end
    # An explicit `@doc` module is renamed and preserved like the parser's form.
    documented = Expr(:block, Meta.parse("@doc \"d\" module B; g() = :B; end"), :(B.g()))
    scope = Module(gensym(:DocRename))
    Core.eval(
        scope,
        weave(
            documented,
            Aspect[];
            config = AspConfig(preserve_module = true, newname_suffix = :_w)
        )
    )
    @test Core.eval(scope, :((B.g(), B_w.g()))) == (:B, :B)
end

@testset "Projected precedence preserves branch order and snapshot storage" begin
    named(name) = Aspect(PC(:call_function; pattern = name), @AdviceNothing(); name)
    names = [:a, :b, :c, :x, :y, :d, :unused]
    aspects = named.(names)
    edges = [:a=>:x, :b=>:y, :x=>:c, :x=>:d, :y=>:d, :a=>:y, :a=>:x]
    snapshot = inspect_aspects(aspects; precedence = edges)
    original_order = copy(snapshot.order)
    projected = filter_aspects(
        a -> a.name in (:a, :b, :c, :d, :unused),
        snapshot;
        precedence = :project
    )
    @test projected.precedence == [:a=>:c, :a=>:d, :b=>:d]
    @test projected.registration_indices == [1, 2, 3, 6, 7]
    @test projected.order == [1, 2, 3, 4, 5]
    @test snapshot.precedence == edges && snapshot.order == original_order
    @test projected.precedence !== snapshot.precedence
    @test isempty(filter_aspects(_ -> false, snapshot; precedence = :project).aspects)
    @test filter_aspects(a -> a.name == :unused, snapshot; precedence = :project).precedence ==
          Pair{Symbol, Symbol}[]
end

@testset "Tagged blocks preserve modules without duplicating side effects" begin
    code = quote
        events = Symbol[]
        @attr tracked begin
            push!(events, :once)
            module A
            value = 1
            end
        end
        (A.value, A_w.value, events)
    end
    config = AspConfig(preserve_module = true, newname_suffix = :_w)
    p = preview_weave(code, Aspect[]; config)
    @test Core.eval(Module(), p.after) == (1, 1, [:once])
    collision = quote
        @attr tracked begin
            module A end
        end
        module W_A end
    end
    @test_throws ArgumentError weave(
        collision,
        Aspect[];
        config = AspConfig(preserve_module = true, newname_prefix = :W_)
    )
end

@testset "Nested documented modules preserve their location and atomic scope" begin
    source = quote
        events = Symbol[]
        @attr tracked begin
            @attr inner begin
                push!(events, :before)
                "A documented module"
                module A
                module Inner end
                value = 3
                end
                push!(events, :after)
            end
        end
        (A.value, A_w.value, isdefined(A_w, :Inner), isdefined(A_w, :Inner_w), events)
    end
    for detail in (:full, :generated)
        config = AspConfig(preserve_module = true, newname_suffix = :_w)
        preview = preview_weave(source, Aspect[]; config, detail)
        @test Core.eval(Module(), preview.after) == (3, 3, true, false, [:before, :after])
    end
end

@testset "Registration rejects aliased entries with overlapping signatures" begin
    for names in (
        (:asp_code, :asp_code_nr),
        (:asp_src, :asp_src_nr),
        (Symbol("@asp"), Symbol("@asp_nr"))
    )
        scope = Module()
        Core.eval(scope, quote
            shared_entry(x::Int) = x + 1
            const $(names[1]) = shared_entry
            const $(names[2]) = shared_entry
        end)
        before = collect(methods(Base.invokelatest(getfield, scope, :shared_entry)))
        @test !check_registration(scope).allowed
        @test_throws ArgumentError setupasp(Aspect[]; scope)
        @test collect(methods(Base.invokelatest(getfield, scope, :shared_entry))) == before
        @test !isdefined(scope, AspectWeaver.Weaving.registered_weaver_slot)
    end
    scope = Module()
    Core.eval(scope, quote
        function shared_entry end
        const asp_code = shared_entry
        const asp_src = shared_entry
    end)
    @test check_registration(scope).allowed
    setupasp(Aspect[]; scope)
    @test Base.invokelatest(Base.invokelatest(getfield, scope, :asp_code), :(1 + 1)) == 2
end

@testset "Introduction vectors retain registration order and live replacement" begin
    first = Introduction(PC(:struct; pattern = :Box), _ -> :(probe(::Box) = 1))
    second = Introduction(PC(:struct; pattern = :Box), _ -> :(probe(::Box) = 2))
    code = :(
        begin
            struct Box end
            probe(Box())
        end
    )
    for offset in (0, -2, 5)
        intros = OffsetAspectVector(Introduction[first], offset)
        snapshot = inspect_aspects(Aspect[]; introductions = intros)
        @test Core.eval(Module(), weave(code, Aspect[]; introductions = intros)) == 1
        @test Core.eval(Module(), weave(code, snapshot)) == 1
        scope = Module()
        setupasp(Aspect[]; scope, introductions = intros)
        @test Core.eval(
            Module(),
            Base.invokelatest(Base.invokelatest(getfield, scope, :asp_code_nr), code)
        ) == 1
        intros[offset] = second
        @test Core.eval(
            Module(),
            Base.invokelatest(Base.invokelatest(getfield, scope, :asp_code_nr), code)
        ) == 2
        @test Core.eval(Module(), weave(code, snapshot)) == 1
    end
end

@testset "Projection reuses shared removed chains without changing edge order" begin
    names = [Symbol(:source, i) for i = 1:32]
    removed = [Symbol(:removed, i) for i = 1:128]
    all_names = [names; removed; :first_target; :second_target]
    aspects = [
        Aspect(PC(:call_function; pattern = name), @AdviceNothing(); name) for
        name in all_names
    ]
    edges = [
        Pair{Symbol, Symbol}[name=>first(removed) for name in names];
        [removed[i]=>removed[i+1] for i = 1:127];
        last(removed)=>:second_target;
        last(removed)=>:first_target;
        first(names)=>first(removed)
    ]
    snapshot = inspect_aspects(aspects; precedence = edges)
    projected = filter_aspects(a -> !(a.name in removed), snapshot; precedence = :project)
    @test projected.precedence ==
          [name=>target for name in names for target in (:second_target, :first_target)]
    @test snapshot.precedence == edges
end

@testset "Projection shares frontiers along a removed chain" begin
    make(names) = [Aspect(PC(:call_function), @AdviceNothing(); name) for name in names]
    function chain(n)
        removed = [Symbol(:R, i) for i = 1:n]
        leaves = [Symbol(:L, i) for i = 1:n]
        edges = Pair{Symbol, Symbol}[:H=>first(removed)]
        append!(edges, (removed[i] => removed[i+1] for i = 1:(n-1)))
        append!(edges, (last(removed) => leaf for leaf in leaves))
        snapshot = inspect_aspects(make([:H; removed; leaves]); precedence = edges)
        kept = findall(a -> !(a.name in removed), snapshot.aspects)
        snapshot, kept, leaves
    end
    small, kept, _ = chain(8)
    AspectWeaver.Weaving.project_precedence(small, kept)
    snapshot, kept, leaves = chain(2048)
    bytes = @allocated AspectWeaver.Weaving.project_precedence(snapshot, kept)
    @test bytes < 30_000_000
    @test AspectWeaver.Weaving.project_precedence(snapshot, kept) ==
          [:H => leaf for leaf in leaves]

    # A branch merges and deduplicates; a kept Aspect stops the walk, and upstream
    # Aspects sharing a chain each get its frontier.
    edges = [
        :A => :r1,
        :B => :r1,
        :r1 => :r2,
        :r2 => :r3,
        :r2 => :r4,
        :r3 => :K,
        :r4 => :K,
        :r4 => :L,
        :K => :r5,
        :r5 => :M,
        :A => :r2
    ]
    all_names = [:A, :B, :r1, :r2, :r3, :r4, :r5, :K, :L, :M]
    branching = inspect_aspects(make(all_names); precedence = edges)
    gone = (:r1, :r2, :r3, :r4, :r5)
    @test filter_aspects(a -> !(a.name in gone), branching; precedence = :project).precedence ==
          [:A => :K, :A => :L, :B => :K, :B => :L, :K => :M]
    @test branching.precedence == edges
end

@testset "Configuration order arrays are independently owned" begin
    aspects=[
        Aspect(PC(:call_function), @AdviceNothing(); name = name) for name in (:a, :b, :c)
    ]
    for precedence in (Pair{Symbol, Symbol}[], [:c=>:a])
        first=inspect_aspects(aspects; precedence)
        second=inspect_aspects(aspects; precedence)
        expected=copy(second.order)
        @test first.order !== second.order
        empty!(first.order)
        @test second.order == expected
        @test inspect_aspects(aspects; precedence).order == expected
    end
end

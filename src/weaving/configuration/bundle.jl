export AspectBundle

escape_bundle_name_part(part::Symbol) =
    replace(String(part), "\\" => "\\\\", "[" => "\\[", "]" => "\\]", "." => "\\.")

"""Named reusable definitions owned by an ordinary Julia module.

`pointcuts` and `aspects` are NamedTuples of Pointcut and Aspect values. Each
aspect's name is replaced by the owner's full module path plus its entry key.
An optional `instance` Symbol is inserted as `Owner[instance].key`, so one
factory can produce several simultaneously composable bundles; `nothing` keeps
the `Owner.key` form. A backslash, `[`, `]` or `.` inside `instance` or a key is
written with a preceding backslash, so different instance and key pairs get
different names.
Declaration order is preserved. Introductions are stored as an immutable tuple.
Construction neither runs generators nor registers a weaver.

Generators and their captures remain references. Generated syntax must explicitly
bind provider helpers (for example with GlobalRef); bare names resolve in the
consumer. Bundles are source/library reuse containers, not a serialization format.
"""
struct AspectBundle{P <: NamedTuple, A <: NamedTuple, I <: Tuple}
    owner::Module
    pointcuts::P
    aspects::A
    introductions::I
    instance::Union{Nothing, Symbol}

    function AspectBundle(
        owner::Module;
        pointcuts = NamedTuple(),
        aspects = NamedTuple(),
        introductions = Introduction[],
        instance = nothing
    )
        pointcuts isa NamedTuple && all(pc -> pc isa Pointcut, values(pointcuts)) ||
            throw(ArgumentError("pointcuts requires a NamedTuple of Pointcut values"))
        aspects isa NamedTuple && all(aspect -> aspect isa Aspect, values(aspects)) ||
            throw(ArgumentError("aspects requires a NamedTuple of Aspect values"))
        introductions isa Union{AbstractVector, Tuple} &&
        all(intro -> intro isa Introduction, introductions) || throw(
            ArgumentError(
                "introductions requires a vector or tuple of Introduction values"
            )
        )
        instance === nothing ||
            instance isa Symbol && instance !== Symbol("") ||
            throw(ArgumentError("instance requires nothing or a non-empty Symbol"))
        path = join(string.(fullname(owner)), ".")
        prefix =
            instance === nothing ? path :
            string(path, "[", escape_bundle_name_part(instance), "]")
        named = NamedTuple{keys(aspects)}(
            map(keys(aspects), values(aspects)) do key, aspect
                name = Symbol(prefix, ".", escape_bundle_name_part(key))
                Aspect(aspect.pointcut, aspect.advices; name)
            end
        )
        frozen = Tuple(introductions)
        new{typeof(pointcuts), typeof(named), typeof(frozen)}(
            owner,
            pointcuts,
            named,
            frozen,
            instance
        )
    end
end

"""Snapshot bundles in argument and declaration order, without registration.

Default introductions concatenate the bundles' declarations. An explicit
`introductions` keyword replaces those defaults. Duplicate qualified aspect names
are rejected by the existing snapshot validation; no entries are deduplicated.
Consumer configuration and all registration vectors belong to the new snapshot.
"""
function inspect_aspects(
    first::AspectBundle,
    rest::AspectBundle...;
    config::AspConfig = AspConfig(),
    sym_prefix::Symbol = gensym(:aspect),
    precedence = Pair{Symbol, Symbol}[],
    introductions = Introduction[
        intro for bundle in (first, rest...) for intro in bundle.introductions
    ]
)
    aspects =
        Aspect[aspect for bundle in (first, rest...) for aspect in values(bundle.aspects)]
    inspect_aspects(aspects; config, sym_prefix, precedence, introductions)
end

"""
    weave(ex, bundle::AspectBundle; config, sym_prefix, precedence, introductions,
          kwargs...)

Weave `ex` with the snapshot `inspect_aspects(bundle; config, sym_prefix, precedence,
introductions)`, without registering anything. `introductions` defaults to the
bundle's declarations. The other keywords are those of
`weave(ex, ::AspectConfiguration)`, including `expect_matches` and `max_output_nodes`.

The bundle's Aspects have qualified names, `Owner.key` or `Owner[instance].key`, and
`expect_matches` uses them: write `Symbol("Provider.audit") => 1` for the entry `audit`
of a bundle owned by the module `Provider`. The entry key alone is an unknown name.
"""
function weave(
    ex,
    bundle::AspectBundle;
    config::AspConfig = AspConfig(),
    sym_prefix::Symbol = gensym(:aspect),
    precedence = Pair{Symbol, Symbol}[],
    introductions = collect(Introduction, bundle.introductions),
    kwargs...
)
    snapshot = inspect_aspects(bundle; config, sym_prefix, precedence, introductions)
    # The snapshot is owned by this call, so its validated order is reused.
    keys(kwargs) ⊆ SNAPSHOT_WEAVE_KEYWORDS || return weave(ex, snapshot; kwargs...)
    weave_owned(ex, snapshot; kwargs...)
end



function setupasp(bundle::AspectBundle; scope::Module = Main, kwargs...)
    setupasp_snapshot(inspect_aspects(bundle; kwargs...), identity; scope)
end

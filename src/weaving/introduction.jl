export Introduction, IntroductionTarget, IntroducedSupertype, IntroducedField

"""Copied syntax supplied to an introduction generator; modulepath is not a resolved Module."""
struct IntroductionTarget
    name::Symbol
    typeexpr
    modulepath::Tuple{Vararg{Symbol}}
    originalstruct::Expr
end

function copy_introduction_target(name, ex, modulepath)
    # The generator may mutate either field without changing the other field.
    IntroductionTarget(
        name,
        ast_deepcopy(introduction_struct_head(ex)),
        modulepath,
        ast_deepcopy(ex)
    )
end

"""Introduce methods, outer constructors, a supertype or fields into structs
selected by @PointcutStruct.

The generator receives IntroductionTarget and returns a method Expr, a vector,
or a block of methods, optionally mixed with `IntroducedSupertype` and
`IntroducedField` values. Every method must have a required positional argument
annotated with the target type (possibly Type{Target}), be its outer
constructor, or be a method of its callable objects, `(self::Target)(...)` or
`(::Target)(...)`, whose collision keys contain the receiver's type but not its
name. Positional defaults count as one method per arity they create, and a
vararg collides with every arity it accepts with the same argument syntax.
A constructor that accepts no positional arguments is rejected for a
`Base.@kwdef` struct with fields, as it would overwrite the keyword constructor.
Collision checks compare only supported source syntax; they do not resolve
aliases, imports or Julia dispatch.
Foreign generic functions must be explicitly qualified in generated syntax.
The callable type is retained. Use Introduction[...] for live vectors whose
entries will be replaced by introductions with different callable types.
"""
struct Introduction{F}
    pointcut::Pointcut
    generator::F
    module_roots::Tuple{Vararg{Module}}
    function Introduction(pointcut::Pointcut, generator::F) where {F}
        struct_pointcut(pointcut) ||
            throw(ArgumentError("Introduction requires a provably struct-only pointcut"))
        require_static_pointcut(
            pointcut,
            "Introduction pointcuts are selected statically and must not contain dynamic conditions"
        )
        new{F}(pointcut, generator, generator_modules(generator))
    end
end

"""
    IntroducedSupertype(expr)

Make a selected struct that declares no supertype a subtype of `expr`. The
supertype is syntax (a name, `A.B` or `T{...}`) and is not evaluated during
weaving; Julia checks that it is an abstract type when the struct is defined.
At most one supertype can be introduced into a struct.
"""
struct IntroducedSupertype
    expr::Any
    function IntroducedSupertype(expr)
        try
            new(walk_runtime_syntax(identity, expr, :type))
        catch err
            err isa ArgumentError || rethrow()
            throw(
                ArgumentError(
                    "IntroducedSupertype requires a name, A.B or T{...} syntax; got $(repr(expr))"
                )
            )
        end
    end
end

"""
    IntroducedField(:(name::T = default))

Append a field with a default value to a selected struct.

Without inner constructors (plain or `Base.@kwdef`), the automatic positional
constructors gain one argument per introduced field, and outer constructors
with the original field count fill the defaults. Keyword construction of a
`Base.@kwdef` struct keeps working. With inner constructors (not combined with
`Base.@kwdef`), every `new(...)` call must pass exactly the original field
count; the defaults are appended to each call.
"""
struct IntroducedField
    name::Symbol
    expr::Expr
    function IntroducedField(expr)
        Meta.isexpr(expr, :(=), 2) || throw(
            ArgumentError(
                "IntroducedField requires `name = default` or `name::T = default`; got $(repr(expr))"
            )
        )
        lhs = expr.args[1]
        name =
            lhs isa Symbol ? lhs :
            Meta.isexpr(lhs, :(::), 2) && lhs.args[1] isa Symbol ? lhs.args[1] :
            throw(ArgumentError("IntroducedField requires a field name; got $(repr(lhs))"))
        new(name, copy_introduction_syntax(expr))
    end
end

function validate_introductions(introductions)
    introductions isa AbstractVector{<:Introduction} ||
        throw(ArgumentError("introductions requires an AbstractVector{Introduction}"))
    nothing
end

introduction_vector(introductions::AbstractVector{<:Introduction}) =
    copyto!(Vector{Introduction}(undef, length(introductions)), introductions)

introduction_error(message) = throw(ArgumentError("Introduction: $message"))

# Keep names syntactic. Imported aliases and differently qualified names are not
# assumed equal without resolving bindings (which this transformation never does).
function introduction_name(ex)
    ex isa Symbol && return (ex,)
    if Meta.isexpr(ex, :.) && length(ex.args) == 2
        prefix = introduction_name(ex.args[1])
        suffix = ex.args[2]
        suffix isa QuoteNode && suffix.value isa Symbol ||
            introduction_error("unsupported qualified name")
        return (prefix..., suffix.value)
    end
    introduction_error("unsupported function name")
end

"""The callee of a method signature, classified once for the collision keys, the
ownership of the selected type and the constructor protection.

`kind` is `:generic` for a plain or qualified function name, which constructs the
selected type when it names it, `:constructor` for a curly callee `T{...}`, or
`:callable` for a receiver `(self::T)` or `(::T)`, whose method is a call of an
object of type `T`. `name` is the called name, or the receiver's type syntax.
`types` holds the type syntax in the callee: the parameters of a curly callee, or
the receiver's type.

`IntroductionCallee(callee, bound)` classifies `callee` of a signature with the where
names `bound`. A receiver `Type{T}` declares a constructor of `T` and is rejected.
"""
struct IntroductionCallee
    kind::Symbol
    name::Any
    types::Vector{Any}
end

# `Type` names the builtin unless a where binder shadows it; `Core.Type` and
# `Base.Type` always do.
builtin_type_name(x, bound) =
    x === :Type ? !(:Type in bound) :
    x in (:(Core.Type), :(Base.Type), GlobalRef(Core, :Type), GlobalRef(Base, :Type))

function IntroductionCallee(callee, bound)
    if Meta.isexpr(callee, :curly)
        args = ex_args(callee)
        return IntroductionCallee(:constructor, args[1], args[2:end])
    elseif Meta.isexpr(callee, :(::))
        args = ex_args(callee)
        length(args) == 1 ||
            length(args) == 2 && args[1] isa Symbol ||
            introduction_error("unsupported callable receiver $callee")
        receiver = args[end]
        Meta.isexpr(receiver, :curly) &&
            builtin_type_name(ex_args(receiver)[1], bound) &&
            introduction_error("unsupported callable receiver $callee")
        return IntroductionCallee(:callable, receiver, Any[receiver])
    end
    IntroductionCallee(:generic, callee, Any[])
end

"""The generic part of a key: the function name, the constructed name with its
parameters, or the receiver's type, whose names `variables` maps to where binders."""
function introduction_generic(callee::IntroductionCallee, variables)
    callee.kind === :generic && return (:generic, introduction_name(callee.name))
    callee.kind === :callable &&
        return (:callable, introduction_type(callee.name, variables))
    (
        :constructor,
        introduction_name(callee.name),
        Tuple(introduction_type(arg, variables) for arg in callee.types)
    )
end

"""The syntactic name of the type in the key of a receiver's type, or `nothing` for
a where variable or other type syntax."""
function introduction_receiver_name(type)
    tag = first(type)
    tag === :name && return (type[2],)
    tag === :qualified && return type[2]
    tag === :curly && return introduction_receiver_name(first(type[2]))
    nothing
end

"""How messages write the function name of `introduction_key_name`."""
introduction_function_label(name) =
    first(name) === :callable ? "(::$(join(name[2], '.')))" : join(name, '.')

function introduction_type(ex, variables)
    ex isa Symbol && return haskey(variables, ex) ? (:variable, variables[ex]) : (:name, ex)
    ex isa QuoteNode &&
        (ex.value isa Symbol || ex.value isa Integer) &&
        return (:literal, typeof(ex.value), ex.value)
    ex isa Integer && return (:literal, typeof(ex), ex)
    if ex isa Expr && ex.head in (:curly, :tuple, :(<:), :(>:))
        isempty(ex.args) && introduction_error("empty type expression")
        return (ex.head, Tuple(introduction_type(arg, variables) for arg in ex.args))
    elseif Meta.isexpr(ex, :.)
        return (:qualified, introduction_name(ex))
    end
    introduction_error("unsupported type expression $ex")
end

"""Call `visit` on each name that `introduction_type` could read as a variable,
left to right; qualified names and literals are skipped."""
function type_variables!(visit, ex)
    if ex isa Symbol
        visit(ex)
    elseif ex isa Expr && ex.head in (:curly, :tuple, :(<:), :(>:))
        foreach(arg -> type_variables!(visit, arg), ex.args)
    end
    nothing
end

# The collision keys read one bound per binder, so two-sided bounds stay unsupported.
function binder_name(binder)
    parts =
        binder isa Symbol || Meta.isexpr(binder, (:(<:), :(>:)), 2) ?
        parse_where_parameter(binder) : nothing
    isnothing(parts) && introduction_error("unsupported where binder")
    parts.name
end

collect_symbols!(names, ex::Symbol) = push!(names, ex)
collect_symbols!(names, ex::Expr) = foreach(arg -> collect_symbols!(names, arg), ex.args)
collect_symbols!(names, _) = names

# Only the builtin is a vararg: `Vararg` unless a where binder shadows it, or
# `Core.Vararg` and `Base.Vararg`. Other qualified names ending in `Vararg` are
# ordinary types.
vararg_name(ex, bound) =
    ex == :Vararg && !(:Vararg in bound) ||
    Meta.isexpr(ex, :., 2) &&
    ex.args[1] in (:Core, :Base) &&
    ex.args[2] == QuoteNode(:Vararg)

# An omitted annotation is `Core.Any`, which no where binder can shadow. It has the
# key of an `Any` annotation that no where binder shadows.
const INTRODUCTION_ANY = (:name, :Any)

"""The key of the bound of where binder `binder`, whose names `variables` maps to
where binders. `T <: Any` declares the same method as `T`, so it is unbounded."""
function introduction_bound_key(binder, variables)
    binder isa Symbol && return (:unbounded,)
    type = introduction_type(binder.args[2], variables)
    binder.head === :(<:) && type == INTRODUCTION_ANY ? (:unbounded,) : (binder.head, type)
end

"""The key of one argument's declared type: `nothing` for an omitted annotation,
or the annotation syntax, whose names `variables` maps to where binders."""
introduction_argument_type(annotation, variables) =
    isnothing(annotation) ? INTRODUCTION_ANY : introduction_type(annotation, variables)

"""One positional argument as the positions it fills, shared by the signature
analysis, the keys and their overlaps.

`kind` is `:single` for one argument, `:fixed` for a `Vararg{T, N}` with a literal
count, which fills `count` positions of type `T`, or `:tail` for a trailing vararg,
which fills any number of them. `annotation` is the type syntax of each position, or
`nothing` when the annotation is omitted.
"""
struct IntroductionPositional
    annotation::Any
    kind::Symbol
    count::Int
end

"""Whether the type syntax of `argument` is in the method that it is part of; a zero
count leaves it out, as Julia does."""
introduction_positional_typed(argument::IntroductionPositional) =
    argument.kind !== :fixed || argument.count > 0

# Positions of one type that a key keeps one by one; a longer run of equal positions
# is one `(:repeat, type, count)` entry, so a large count builds no long key.
const INTRODUCTION_REPEAT_LIMIT = 64

"""The declared positions of one positional argument, as an `IntroductionPositional`.

The type is the annotation syntax, or `nothing` when the annotation is omitted,
including the element type of an unparameterized `Vararg`. `bound` holds the
where names. With `destructuring`, a destructured argument such as `(a, b)::T`
dispatches on its annotation, or on `Any` without one. The count of a fixed
`Vararg{T, N}` must be a nonnegative `Int` literal.
"""
function introduction_argument(arg, bound; destructuring = false)
    annotation, vararg = introduction_argument_parts(arg, bound; destructuring)
    vararg === false && return IntroductionPositional(annotation, :single, 1)
    vararg === true && return IntroductionPositional(annotation, :tail, 0)
    IntroductionPositional(annotation, :fixed, vararg)
end

function introduction_argument_parts(arg, bound; destructuring)
    if destructuring
        parts = argument_declaration(arg, ())
        if Meta.isexpr(parts.binding, :tuple)
            arg = isnothing(parts.annotation) ? :_ : Expr(:(::), parts.annotation)
            parts.variadic && (arg = Expr(:..., arg))
        end
    end
    vararg = Meta.isexpr(arg, :..., 1)
    vararg && (arg = arg.args[1])
    arg isa Symbol && return nothing, vararg
    Meta.isexpr(arg, :(::)) &&
    length(arg.args) in (1, 2) &&
    (length(arg.args) == 1 || arg.args[1] isa Symbol) ||
        introduction_error("unsupported positional argument $arg")
    annotation = arg.args[end]
    # `xs::Vararg{T}` is the same declaration as `xs::T...`.
    if !vararg && (
        vararg_name(annotation, bound) ||
        Meta.isexpr(annotation, :curly) && vararg_name(annotation.args[1], bound)
    )
        Meta.isexpr(annotation, :curly) || return nothing, true
        length(annotation.args) == 2 && return annotation.args[2], true
        count = length(annotation.args) == 3 ? annotation.args[3] : nothing
        # Julia's lowering takes only an `Int` count; a where-bound count is a set
        # of lengths, which the keys do not compare.
        count isa Int && count >= 0 || introduction_error(
            "Vararg count must be a nonnegative Int literal; got $annotation"
        )
        return annotation.args[2], count
    end
    annotation, vararg
end

"""The binders named in `used`, or in the bounds of binders already kept, in
declaration order. Unlike `ordered_used_binders`, a bound may name any binder.
Each kept binder's bound is walked once; `used` gains the names in those bounds.
"""
function used_binders!(used, binders)
    info = IntroductionBinders(binders)
    # A repeated name keeps every binder with it; the index holds only the last.
    length(info.index) == length(binders) || return used_binders_fixpoint!(used, binders)
    seen = falses(length(binders))
    queue = Int[]
    for (i, binder) in enumerate(binders)
        binder_name(binder) in used && (seen[i] = true; push!(queue, i))
    end
    next = 1
    while next <= length(queue)
        i = queue[next]
        next += 1
        for name in inferred_bound_names(info.binders[i], bound_names!(info, i))
            name in used && continue
            push!(used, name)
            j = get(info.index, name, 0)
            j == 0 || seen[j] || (seen[j] = true; push!(queue, j))
        end
    end
    binders[seen]
end

function used_binders_fixpoint!(used, binders)
    while true
        kept = [binder for binder in binders if binder_name(binder) in used]
        count = length(used)
        for binder in kept
            binder isa Expr || continue
            names = Symbol[]
            collect_symbols!(names, binder.args[2])
            union!(used, inferred_bound_names(binder, names))
        end
        length(used) == count && return kept
    end
end

# Julia's default outer constructor infers a type parameter from the field types and
# from the upper bounds of inferred parameters. Julia 1.10 and 1.11 also read the
# lower bounds; from 1.12 a parameter that occurs only in a lower bound is not
# inferred, and the constructor is not defined.
const CONSTRUCTOR_INFERS_LOWER_BOUNDS = VERSION < v"1.12-"

"""The `names` of the bound of `binder` that the default outer constructor infers from."""
inferred_bound_names(binder, names) =
    CONSTRUCTOR_INFERS_LOWER_BOUNDS || !Meta.isexpr(binder, :(>:), 2) ? names : Symbol[]

"""The where binders of one signature, shared by the keys of its created methods.

`index` maps each binder name to its position. `bounds` caches, per binder, the
names in its bound, empty for an unbounded binder; `nothing` until first needed.
"""
struct IntroductionBinders
    binders::Vector{Any}
    index::Dict{Symbol, Int}
    bounds::Vector{Union{Nothing, Vector{Symbol}}}
end

function IntroductionBinders(binders)
    index = Dict{Symbol, Int}()
    for (i, binder) in enumerate(binders)
        index[binder_name(binder)] = i
    end
    IntroductionBinders(
        binders,
        index,
        fill!(Vector{Union{Nothing, Vector{Symbol}}}(undef, length(binders)), nothing)
    )
end

function bound_names!(info::IntroductionBinders, i)
    names = info.bounds[i]
    isnothing(names) || return names
    binder = info.binders[i]
    names = Symbol[]
    binder isa Expr && collect_symbols!(names, binder.args[2])
    info.bounds[i] = names
end

"""The indices of the where binders named in `used`, or in the bounds of kept binders.

As in a method definition, a bound names only the binders declared before it, in
the order `introduction_signature_call` collects them; a later name is an outer one.
Each kept binder's bound is walked once.
"""
function ordered_used_binders(used, info::IntroductionBinders)
    kept = Int[]
    isempty(info.binders) && return kept
    seen = falses(length(info.binders))
    for name in used
        i = get(info.index, name, 0)
        i == 0 || seen[i] || (seen[i] = true; push!(kept, i))
    end
    next = 1
    while next <= length(kept)
        i = kept[next]
        next += 1
        for name in bound_names!(info, i)
            j = get(info.index, name, 0)
            0 < j < i && !seen[j] && (seen[j] = true; push!(kept, j))
        end
    end
    sort!(kept)
end

"""Whether no bound of the binders at `indices` names an earlier binder, which
`ordered_used_binders` would have kept."""
independent_binders(info::IntroductionBinders, indices) = all(indices) do i
    info.binders[i] isa Symbol ||
        all(name -> !(0 < get(info.index, name, 0) < i), bound_names!(info, i))
end

"""The bounds of the dependent where binders at `indices`, in the order of
`variables`, or `nothing` where the order-free form is not unique.

`variables` maps each kept binder to its first use in the types, and `uses` counts
those uses. A bound that is an earlier binder declares the same method with the
two binders exchanged (`S <: T` is `T >: S`), so it is read as an edge and kept
on the later-numbered binder, or on the other one when that bound is taken.
Every other bound stays on its binder, and sees only the binders declared before
it. A binder that occurs in no type, or an edge end that occurs twice (a binder
that occurs twice can be diagonal, which the side of the bound changes), keeps
the declaration-order key.
"""
function dependent_binder_bounds(info::IntroductionBinders, indices, variables, uses)
    length(variables) == length(indices) || return nothing
    bounds = Vector{Any}(nothing, length(indices))
    edges = Tuple{Int, Int}[]
    scope = Dict{Symbol, Int}()
    for i in indices
        binder = info.binders[i]
        name = binder_name(binder)
        number = variables[name]
        if binder isa Expr
            head, bound = binder.head, binder.args[2]
            if bound isa Symbol && 0 < get(info.index, bound, 0) < i
                uses[name] == 1 && uses[bound] == 1 || return nothing
                other = variables[bound]
                push!(edges, head === :(<:) ? (number, other) : (other, number))
            else
                key = introduction_bound_key(binder, scope)
                key == (:unbounded,) || (bounds[number] = key)
            end
        end
        scope[name] = number
    end
    for (lower, upper) in sort!(edges)
        a, b = minmax(lower, upper)
        slot, other =
            isnothing(bounds[b]) ? (b, a) : isnothing(bounds[a]) ? (a, b) : return nothing
        bounds[slot] = (slot == lower ? :(<:) : :(>:), (:variable, other))
    end
    Tuple(something(bound, (:unbounded,)) for bound in bounds)
end

# One finite key per method that Julia creates: a positional default creates a
# shorter method, and a trailing `(:vararg, T)` stands for every longer arity.
# A fixed `Vararg{T, N}` fills N positions of `T`, as N arguments would.
# Like Julia's lowering, a shorter method drops where binders it does not use.
# `vararg` is `nothing`, or the trailing `:tail` or `:fixed` `IntroductionPositional`.
function introduction_key(callee, binders, annotations, vararg)
    info = IntroductionBinders(binders)
    introduction_key(
        IntroductionCallee(callee, keys(info.index)),
        info,
        annotations,
        vararg
    )
end

# The type syntax in the callee, a curly callee's parameters or a receiver's type,
# precedes the positional arguments, as in the method's signature.
function introduction_key(
    callee::IntroductionCallee,
    info::IntroductionBinders,
    annotations,
    vararg
)
    used = Set{Symbol}()
    foreach(arg -> collect_symbols!(used, arg), callee.types)
    foreach(arg -> collect_symbols!(used, arg), annotations)
    isnothing(vararg) ||
        introduction_positional_typed(vararg) && collect_symbols!(used, vararg.annotation)
    indices = ordered_used_binders(used, info)
    kept = info.binders[indices]
    variables = Dict{Symbol, Int}()
    bounds = Any[]
    if independent_binders(info, indices)
        # Binders whose bounds name no earlier binder declare the same method in
        # any order, so they are numbered by first occurrence in the types instead.
        names = Set{Symbol}(binder_name(binder) for binder in kept)
        number!(name) = name in names && get!(variables, name, length(variables) + 1)
        foreach(arg -> type_variables!(number!, arg), callee.types)
        foreach(arg -> type_variables!(number!, arg), annotations)
        isnothing(vararg) ||
            introduction_positional_typed(vararg) &&
            type_variables!(number!, vararg.annotation)
        foreach(binder -> number!(binder_name(binder)), kept)
        resize!(bounds, length(kept))
        # A bound sees no binder here, so every name in it is an outer one.
        outer = Dict{Symbol, Int}()
        for binder in kept
            bounds[variables[binder_name(binder)]] = introduction_bound_key(binder, outer)
        end
    else
        # Number the binders by first use, as above, but keep the bounds in a
        # declaration-order key where that order-free form is not unique.
        names = Set{Symbol}(binder_name(binder) for binder in kept)
        uses = Dict{Symbol, Int}()
        function use!(name, n = 1)
            name in names || return nothing
            get!(variables, name, length(variables) + 1)
            uses[name] = get(uses, name, 0) + n
            nothing
        end
        foreach(arg -> type_variables!(use!, arg), callee.types)
        foreach(arg -> type_variables!(use!, arg), annotations)
        # The elements of a vararg tail occur any number of times, and those of a
        # fixed run once per position.
        isnothing(vararg) ||
            introduction_positional_typed(vararg) && type_variables!(
                name -> use!(name, vararg.kind === :tail ? 2 : vararg.count),
                vararg.annotation
            )
        dependent = dependent_binder_bounds(info, indices, variables, uses)
        if isnothing(dependent)
            empty!(variables)
            # Each bound sees only the kept binders declared before it.
            for (i, binder) in enumerate(kept)
                push!(bounds, introduction_bound_key(binder, variables))
                variables[binder_name(binder)] = i
            end
        else
            append!(bounds, dependent)
        end
    end
    bounds = Tuple(bounds)
    generic = introduction_generic(callee, variables)
    types =
        Any[introduction_argument_type(annotation, variables) for annotation in annotations]
    counts = nothing
    if !isnothing(vararg) && vararg.kind === :fixed
        counts = fill(1, length(types))
        vararg.count > 0 && (
            push!(types, introduction_argument_type(vararg.annotation, variables));
            push!(counts, vararg.count)
        )
    end
    (isnothing(counts) && length(types) <= INTRODUCTION_REPEAT_LIMIT) ||
        (types = introduction_runs(types, something(counts, fill(1, length(types)))))
    isnothing(vararg) ||
        vararg.kind === :tail &&
        push!(types, (:vararg, introduction_argument_type(vararg.annotation, variables)))
    (generic, bounds), Tuple(types)
end

# Method and `new` syntax is read through `ex_args`, so attribute tags appended
# by `@attr` neither count as arguments nor hide a definition from analysis.

"""The `call` of a method definition's signature, or `nothing`.

`binders` collects the where binders; `strict` rejects return annotations
without exactly one type.
"""
function introduction_signature_call(ex; binders = nothing, strict = false)
    ex isa Expr && ex.head in (:function, :(=)) || return nothing
    args = ex_args(ex)
    isempty(args) && return nothing
    signature = args[1]
    while signature isa Expr && signature.head in (:where, :(::))
        parts = ex_args(signature)
        isempty(parts) && return nothing
        if signature.head == :where
            isnothing(binders) || append!(binders, parts[2:end])
        elseif strict && length(parts) != 2
            introduction_error("unsupported return annotation")
        end
        signature = parts[1]
    end
    Meta.isexpr(signature, :call) && !isempty(ex_args(signature)) ? signature : nothing
end

"""The syntactic positional dispatch of one method definition.

`callee` is the called name and `call` its `IntroductionCallee`. `required` holds
the type syntax of the positional arguments present in every created method,
`nothing` where it is omitted. `binders` holds the where binders with their bounds
and `names` their names. `keys` holds `(group, types)` per
created method, whose arities and where binders the collision checks compare.
"""
struct IntroductionSignature
    callee::Any
    call::IntroductionCallee
    required::Vector{Any}
    binders::Vector{Any}
    names::Vector{Symbol}
    keys::Vector{Any}
end

"""
One positional argument of a signature without its default and its specialization
annotation, and whether it has a default. `argument_declaration` reads the annotation,
around the declaration, `@nospecialize(x = 1)`, or around its bound side,
`@nospecialize(x) = 1`. The method keeps the annotation; only the analysis reads
through it.
"""
function introduction_declaration(arg)
    hasdefault = Meta.isexpr(arg, :kw, 2)
    declaration = hasdefault ? arg.args[1] : arg
    specialization = argument_declaration(arg; signature = true).specialization
    isnothing(specialization) && return declaration, hasdefault
    declaration = specialization.args[3]
    Meta.isexpr(declaration, :(=), 2) && return declaration.args[1], true
    declaration, hasdefault
end

"""The `IntroductionSignature` of a method definition.

`destructuring` also reads destructured positional arguments, as source methods may
declare them.
"""
function introduction_signature(ex; destructuring = false)
    ex isa Expr && ex.head in (:function, :(=)) && length(ex_args(ex)) == 2 ||
        introduction_error("expected a long or short method definition")
    binders = Any[]
    signature = introduction_signature_call(ex; binders, strict = true)
    isnothing(signature) && introduction_error("expected a named method signature")
    names = Symbol[binder_name(binder) for binder in binders]
    allunique(names) || introduction_error("duplicate where binder")
    callee, arguments... = ex_args(signature)
    call = IntroductionCallee(callee, names)
    required = Any[]
    optional = Any[]
    vararg = nothing
    for arg in arguments
        # Keywords do not participate in positional method dispatch.
        Meta.isexpr(arg, :parameters) && continue
        isnothing(vararg) ||
            introduction_error("varargs must be the last positional argument")
        declaration, hasdefault = introduction_declaration(arg)
        argument = introduction_argument(declaration, names; destructuring)
        annotation = argument.annotation
        if argument.kind !== :single
            hasdefault && introduction_error("varargs cannot have a default value")
            vararg = argument
            argument.kind === :fixed || continue
            # A fixed count is required in every created method, as Julia's lowering
            # rejects defaults before it.
            isempty(optional) || introduction_error(
                "a positional argument without a default follows a default"
            )
            Base.add_with_overflow(length(required), argument.count)[2] &&
                introduction_error("Vararg count $(argument.count) is too large")
        elseif hasdefault
            push!(optional, annotation)
        else
            isempty(optional) || introduction_error(
                "a positional argument without a default follows a default"
            )
            push!(required, annotation)
        end
    end
    # The created methods share the binder index and the bounds' names.
    info = IntroductionBinders(binders)
    created = Any[
        introduction_key(call, info, [required; optional[1:n]], nothing) for
        n = 0:(length(optional)-!isnothing(vararg))
    ]
    isnothing(vararg) ||
        push!(created, introduction_key(call, info, [required; optional], vararg))
    # A nonzero fixed count is in every created method; its key reads it from `vararg`.
    !isnothing(vararg) &&
        introduction_positional_typed(vararg) &&
        vararg.kind === :fixed &&
        push!(required, vararg.annotation)
    IntroductionSignature(callee, call, required, binders, names, created)
end

introduction_vararg(types) = !isempty(types) && first(last(types)) === :vararg

"""The key entries of positions with the types `types` and the run lengths `counts`.

Equal adjacent types are one run. A run of at most `INTRODUCTION_REPEAT_LIMIT`
positions is one entry per position, as explicit arguments are; a longer one is a
`(:repeat, type, count)` entry. Explicit arguments and fixed counts of the same
positions so have one key.
"""
function introduction_runs(types, counts)
    runs = Any[]
    lengths = Int[]
    for (type, count) in zip(types, counts)
        count == 0 && continue
        if !isempty(runs) && last(runs) == type
            lengths[end] += count
        else
            push!(runs, type)
            push!(lengths, count)
        end
    end
    entries = Any[]
    for (type, count) in zip(runs, lengths)
        if count <= INTRODUCTION_REPEAT_LIMIT
            foreach(_ -> push!(entries, type), 1:count)
        else
            push!(entries, (:repeat, type, count))
        end
    end
    entries
end

"""The type of key entry `i` of `types` and the positions it fills; a vararg tail
fills `extra`."""
function introduction_entry(types, i, extra)
    entry = types[i]
    tag = first(entry)
    tag === :vararg && return entry[2], extra
    tag === :repeat && return entry[2], entry[3]
    entry, 1
end

"""The number of positions that a key fills before its vararg tail."""
function introduction_arity(types)
    arity = 0
    for i = 1:(length(types)-introduction_vararg(types))
        arity += last(introduction_entry(types, i, 0))
    end
    arity
end

"""Whether a method with these positional types accepts `arity` arguments."""
introduction_covers(types, arity) =
    introduction_vararg(types) ? arity >= introduction_arity(types) :
    arity == introduction_arity(types)

# Two keys overlap when some arity is created by both with the same syntax at
# every position; equal keys are the special case of two fixed arities. The
# overlap is the shortest such arity, or `nothing`.
function introduction_overlap(a, b)
    na = introduction_arity(a)
    nb = introduction_arity(b)
    n = max(na, nb)
    introduction_covers(a, n) && introduction_covers(b, n) || return nothing
    # Walk both by entries; a vararg tail fills the positions after its prefix.
    i = j = 1
    ta = tb = nothing
    ra = rb = 0
    position = 0
    while position < n
        ra == 0 && ((ta, ra) = introduction_entry(a, i, n - na); i += 1)
        rb == 0 && ((tb, rb) = introduction_entry(b, j, n - nb); j += 1)
        ta == tb || return nothing
        step = min(ra, rb)
        ra -= step
        rb -= step
        position += step
    end
    n
end

# Most groups hold one or a few methods and keep the plain list of their types.
# A larger group splits it: two fixed arities overlap only when equal, so they
# are found by hashing, and only vararg keys need the pairwise rule. Type syntax
# holds symbols, integers, types and tuples, for which `isequal` and `==` agree.
"""Distinct recorded types of one large group, split by whether they end in a vararg."""
struct IntroductionKeys
    fixed::Set{Any}
    varargs::Vector{Any}
end

const INTRODUCTION_KEYS_SCAN_LIMIT = 8

function IntroductionKeys(types::Vector{Any})
    recorded = IntroductionKeys(Set{Any}(), Any[])
    foreach(t -> record_introduction_types!(recorded, t), types)
    recorded
end

Base.in(types, recorded::IntroductionKeys) =
    introduction_vararg(types) ? types in recorded.varargs : types in recorded.fixed

function record_introduction_types!(recorded::IntroductionKeys, types)
    if introduction_vararg(types)
        types in recorded.varargs || push!(recorded.varargs, types)
    else
        push!(recorded.fixed, types)
    end
end

const IntroductionKeyGroups = Dict{Any, Union{Vector{Any}, IntroductionKeys}}

"""Recorded positional types per `(space, group)`, where `space` is the module path or,
in the collision context, the collision space of a module declaration.

`declared` holds the key of each created method and identifies declarations.
`empty_tails` holds, for a vararg key whose empty tail drops where binders, the
key of that shortest method; it is compared for overlaps but identifies nothing.
`declarations` holds, for `declared` and `empty_tails` in turn, the first method
signature recorded with each `(space, group, types)`, which collision
messages show. A key recorded without a definition has none.
"""
struct IntroductionKeyTable
    declared::IntroductionKeyGroups
    empty_tails::IntroductionKeyGroups
    declarations::Tuple{Dict{Any, Any}, Dict{Any, Any}}
    names::Set{Any}
end
IntroductionKeyTable() = IntroductionKeyTable(
    IntroductionKeyGroups(),
    IntroductionKeyGroups(),
    (Dict{Any, Any}(), Dict{Any, Any}()),
    Set{Any}()
)

# The where binders that one type syntax names, by their index in the key.
function introduction_variables!(used, type)
    tag = first(type)
    if tag === :variable
        push!(used, type[2])
    elseif tag === :repeat
        introduction_variables!(used, type[2])
    elseif tag in (:curly, :tuple, :(<:), :(>:))
        foreach(arg -> introduction_variables!(used, arg), type[2])
    end
    used
end

function introduction_renumber(type, numbers)
    tag = first(type)
    tag === :variable && return (:variable, numbers[type[2]])
    tag === :repeat && return (:repeat, introduction_renumber(type[2], numbers), type[3])
    tag in (:curly, :tuple, :(<:), :(>:)) || return type
    (tag, Tuple(introduction_renumber(arg, numbers) for arg in type[2]))
end

# A vararg key stands for every longer arity with its binders as written, but its
# empty tail creates a method that, like a shorter method of a default, keeps only
# the binders its remaining arguments, constructor type arguments, receiver type
# and their bounds use. That method's key is `nothing` when it keeps every binder,
# as its group and positions are then those of the vararg key.
function introduction_empty_tail((generic, bounds), types)
    prefix = types[1:(end-1)]
    used = Set{Int}()
    first(generic) === :constructor &&
        foreach(arg -> introduction_variables!(used, arg), generic[3])
    first(generic) === :callable && introduction_variables!(used, generic[2])
    foreach(arg -> introduction_variables!(used, arg), prefix)
    while true
        count = length(used)
        for i in collect(used)
            length(bounds[i]) == 2 && introduction_variables!(used, bounds[i][2])
        end
        length(used) == count && break
    end
    length(used) == length(bounds) && return nothing
    kept = sort!(collect(used))
    numbers = zeros(Int, length(bounds))
    for (n, i) in enumerate(kept)
        numbers[i] = n
    end
    renumber(type) = introduction_renumber(type, numbers)
    generic =
        first(generic) === :constructor ?
        (generic[1], generic[2], map(renumber, generic[3])) :
        first(generic) === :callable ? (generic[1], renumber(generic[2])) : generic
    bounds = Tuple(
        length(bounds[i]) == 2 ? (bounds[i][1], renumber(bounds[i][2])) : bounds[i] for
        i in kept
    )
    (generic, bounds), map(renumber, prefix)
end

"""The recorded types in one group that overlap `types` with the arity of that
overlap, or `nothing`."""
function introduction_search(recorded, types)
    if recorded isa IntroductionKeys
        if introduction_vararg(types)
            for other in recorded.fixed
                arity = introduction_overlap(types, other)
                isnothing(arity) || return other, arity
            end
        elseif types in recorded.fixed
            return types, introduction_arity(types)
        end
        recorded = recorded.varargs
    end
    for other in recorded
        arity = introduction_overlap(types, other)
        isnothing(arity) || return other, arity
    end
    nothing
end

function introduction_search(table::IntroductionKeyTable, modulepath, group, types)
    for (groups, declarations) in
        zip((table.declared, table.empty_tails), table.declarations)
        found = introduction_search(get(groups, (modulepath, group), ()), types)
        isnothing(found) && continue
        other, arity = found
        declaration = get(declarations, (modulepath, group, other), nothing)
        return (; types = other, arity, declaration)
    end
    nothing
end

"""The recorded key in `table` that overlaps `key` within its module and generic, or
`nothing`. A conflict holds the recorded `types`, the positional `arity` at which
both create a method, and the recorded `declaration` (`nothing` if none was recorded).
"""
function introduction_conflict(table, modulepath, (group, types))
    other = introduction_search(table, modulepath, group, types)
    isnothing(other) || return other
    introduction_vararg(types) || return nothing
    tail = introduction_empty_tail(group, types)
    isnothing(tail) ? nothing : introduction_search(table, modulepath, tail...)
end

function record_introduction_types!(groups::IntroductionKeyGroups, group, types)
    recorded = get!(Vector{Any}, groups, group)
    if recorded isa IntroductionKeys
        record_introduction_types!(recorded, types)
    else
        push!(recorded, types)
        length(recorded) > INTRODUCTION_KEYS_SCAN_LIMIT &&
            (groups[group] = IntroductionKeys(recorded))
    end
    nothing
end

"""Record `key` in `table`; `declaration` is the method definition that creates it."""
function record_introduction_key!(table, modulepath, (group, types), declaration = nothing)
    record_introduction_types!(table.declared, (modulepath, group), types)
    push!(table.names, (modulepath, introduction_key_name((group, types))))
    declaration = introduction_signature_record(declaration)
    isnothing(declaration) ||
        get!(first(table.declarations), (modulepath, group, types), declaration)
    introduction_vararg(types) || return nothing
    tail = introduction_empty_tail(group, types)
    isnothing(tail) && return nothing
    record_introduction_types!(table.empty_tails, (modulepath, tail[1]), tail[2])
    isnothing(declaration) ||
        get!(last(table.declarations), (modulepath, tail...), declaration)
    nothing
end

"""Keep signature syntax for collision diagnostics without retaining the method body."""
introduction_signature_record(ex) =
    isnothing(ex) || ex.args[2] === nothing ? ex : Expr(ex.head, ex.args[1], nothing)

"""The positional parts of the method definition `definition` at `arity`: its
`signature` text, the type syntax of the `compared` arguments, the `skipped` parts
that this arity does not compare, and the where variables `unused` at it."""
function introduction_arity_parts(definition, arity)
    binders = Any[]
    # A source call of `Type{T}` is compared as its constructor definition.
    analyzed = something(introduction_type_call_constructor(definition), definition)
    call = introduction_signature_call(analyzed; binders)
    names = Symbol[binder_name(binder) for binder in binders]
    callee, arguments... = ex_args(call)
    prefix = Any[]
    fixed = vararg = nothing
    keywords = false
    for arg in arguments
        if Meta.isexpr(arg, :parameters)
            keywords |= !isempty(arg.args)
            continue
        end
        declaration, _ = introduction_declaration(arg)
        argument = introduction_argument(declaration, names; destructuring = true)
        if argument.kind === :single
            push!(prefix, (argument.annotation, arg))
        elseif argument.kind === :fixed
            fixed = argument
        else
            vararg = (argument.annotation, arg)
        end
    end
    # The compared positions as runs of one type syntax: the arguments this arity
    # passes, a fixed count, and the tail's element at the remaining positions.
    types = Any[first(prefix[i]) for i = 1:min(arity, length(prefix))]
    counts = fill(1, length(types))
    isnothing(fixed) || (push!(types, fixed.annotation); push!(counts, fixed.count))
    rest = arity - sum(counts; init = 0)
    isnothing(vararg) || rest <= 0 || (push!(types, first(vararg)); push!(counts, rest))
    runs = introduction_runs(Any[isnothing(a) ? :Any : a for a in types], counts)
    annotations = Any[a for (a, count) in zip(types, counts) if count > 0]
    # A default is `y::T = 1` in the signature, not the `kw` expression.
    text(arg) = string(Meta.isexpr(arg, :kw, 2) ? Expr(:(=), arg.args...) : arg)
    skipped = String["default argument $(text(arg))" for (_, arg) in prefix[(arity+1):end]]
    !isnothing(vararg) &&
        arity == length(prefix) &&
        push!(skipped, "empty vararg tail $(last(vararg))")
    keywords && push!(skipped, "keyword arguments")
    used = Set{Symbol}()
    foreach(arg -> collect_symbols!(used, arg), IntroductionCallee(callee, names).types)
    foreach(arg -> collect_symbols!(used, arg), annotations)
    kept = Set(names[ordered_used_binders(used, IntroductionBinders(binders))])
    (
        signature = string(introduction_method_signature(definition)),
        compared = String[
            entry isa Tuple ? string(:(Vararg{$(entry[2]), $(entry[3])})) : string(entry)
            for entry in runs
        ],
        skipped,
        unused = String[string(name) for name in names if !(name in kept)]
    )
end

"""The lines explaining that the method definition `declaration` collides with the
`conflict` that `introduction_conflict` found."""
function introduction_collision_details(declaration, conflict)
    arity = conflict.arity
    lines = String["overlapping positional arguments: $arity"]
    for (role, definition) in (("existing", conflict.declaration), ("new", declaration))
        isnothing(definition) && continue
        parts = introduction_arity_parts(definition, arity)
        push!(lines, "$role declaration: $(parts.signature)")
        push!(lines, "  compared argument types: ($(join(parts.compared, ", ")))")
        isempty(parts.skipped) ||
            push!(lines, "  not compared: $(join(parts.skipped, "; "))")
        isempty(parts.unused) || push!(
            lines,
            "  where variables not needed at this arity: $(join(parts.unused, ", "))"
        )
    end
    join(lines, '\n')
end

"""Throw the collision `message`, followed by the lines explaining it."""
introduction_collision_error(message, declaration, conflict) = introduction_error(
    string(message, '\n', introduction_collision_details(declaration, conflict))
)

introduction_key_string((group, types)) = string((group..., types))

"""The syntactic name of the function that a key belongs to: for the calls of a
receiver, `(:callable, name)` with the name of the receiver's type, or `nothing` in
place of a name that the type syntax does not give."""
introduction_key_name(((generic, _), _)) =
    first(generic) === :callable ? (:callable, introduction_receiver_name(generic[2])) :
    generic[2]

"""A copy of the signature of a method definition, with its where binders and return
annotation, without the tags that `@attr` appended."""
introduction_method_signature(method) = copy_introduction_syntax(ex_args(method)[1])

"""Report one constructor that `introduce` planned for a selected struct to `observer`.

`introduce` calls it once per constructor after its checks pass, in the order the
constructors are placed, and never reads its result. `kind` is `:original_arity` for
a constructor that fills introduced field defaults, or `:introduced` for one that a
generator returned. `keys` are the collision keys of the created methods, `calls`
is the constructor call of an original-arity constructor (`nothing` otherwise),
`guarded` tells whether the emitted definition is evaluated after the struct instead
of `method`, and `status` is `:planned`, `:planned_unchecked`, `:omitted_source` or
`:omitted_later_source`. Without an observer it does nothing.
"""
observe_introduction_constructor(
    observer,
    registration,
    modulepath,
    name,
    kind,
    method,
    keys,
    calls,
    guarded,
    status
) = nothing

"""The call by which an original-arity constructor of the struct with `head`
constructs it: the struct, with its parameters, applied to the original field names
and then the introduced ones."""
function introduction_arity_delegate(head, names, introduced)
    Meta.isexpr(head, :(<:)) && (head = head.args[1])
    callee =
        Meta.isexpr(head, :curly) ?
        Expr(:curly, head.args[1], map(binder_name, head.args[2:end])...) : head
    Expr(:call, callee, names..., (field.name for field in introduced)...)
end

# Own the generated syntax without cloning embedded runtime resources. A generator
# may interpolate a sink, Ref, callable or module; those values keep Julia's normal
# reference semantics. Quoted syntax still needs its own mutable Expr nodes.
copy_introduction_syntax(ex) = ex
copy_introduction_syntax(ex::Expr) =
    Expr(ex.head, map(copy_introduction_syntax, ex.args)...)
copy_introduction_syntax(ex::QuoteNode) = QuoteNode(copy_introduction_syntax(ex.value))

# An introduced member does not pass through `prepare_source`, so its copy puts bare
# function bodies in blocks as that does (`block_function_body!`). Quoted syntax is
# copied unchanged, as `prepare_source` leaves it.
introduction_member_syntax(ex) = ex
introduction_member_syntax(ex::QuoteNode) = copy_introduction_syntax(ex)
function introduction_member_syntax(ex::Expr)
    ex.head in (:quote, :inert) && return copy_introduction_syntax(ex)
    rebuilt = Expr(ex.head, map(introduction_member_syntax, ex.args)...)
    expands_macro(rebuilt, aj_macros_to_expand) ? expand_own_macro(rebuilt) :
    block_function_body!(rebuilt)
end

"""Split generator output into method declarations, supertypes and fields."""
function introduction_outputs(output)
    methods = Expr[]
    supertypes = IntroducedSupertype[]
    fields = IntroducedField[]
    function collect_output(ex)
        ex isa LineNumberNode && return
        if ex isa IntroducedSupertype
            push!(supertypes, ex)
        elseif ex isa IntroducedField
            push!(fields, ex)
        elseif ex isa AbstractVector || ex isa Expr && ex.head in (:block, :toplevel)
            foreach(collect_output, ex isa Expr ? ex.args : ex)
        elseif !isnothing(member_definition(ex))
            # Known wrappers stay in the emitted method, as natively they define it.
            push!(methods, introduction_member_syntax(ex))
        else
            introduction_error(
                "generator must return only method declarations, IntroducedSupertype or IntroducedField"
            )
        end
    end
    collect_output(output)
    (; methods, supertypes, fields)
end

kwdef_macro_name(name) = is_base_macro(name, Symbol("@kwdef"))

# Struct declarations and field statements are also read through `ex_args`.

"""Whether `ex` is a `@kwdef`/`Base.@kwdef` call wrapping one struct definition."""
kwdef_struct(ex) =
    Meta.isexpr(ex, :macrocall) &&
    kwdef_macro_name(ex_args(ex)[1]) &&
    Meta.isexpr(ex_args(ex)[end], :struct)

"""Whether `ex` is the parser's `Core.@doc` annotation of a struct, plain or wrapped by
`@kwdef`. Like a documented module, the annotation documents that struct itself, so
introductions see through it and keep the docstring."""
documented_struct(ex) =
    ex_isexpr(ex, :macrocall, 4) &&
    is_base_macro(ex.args[1], Symbol("@doc"), (Core, Base)) &&
    (Meta.isexpr(ex.args[4], :struct) || kwdef_struct(ex.args[4]))

"""Whether `ex` is a `@doc` annotation of a module; its body is a module body."""
documented_module(ex) =
    ex_isexpr(ex, :macrocall, 4) &&
    is_base_macro(ex.args[1], Symbol("@doc"), (Core, Base)) &&
    Meta.isexpr(ex.args[4], :module)

"""The field declaration of a struct body statement without its `@atomic` annotation."""
atomic_field(statement) =
    Meta.isexpr(statement, :macrocall, 3) &&
    is_base_macro(statement.args[1], Symbol("@atomic")) ? statement.args[3] : statement

"""The declaration of a field statement without its `const` or `@atomic` attribute."""
nonconst_field(statement) =
    Meta.isexpr(statement, :const, 1) ? atomic_field(statement.args[1]) :
    atomic_field(statement)

"""Field name declared by a struct body statement (with `@kwdef` defaults), or `nothing`.

Like Julia, only a mutable struct can declare a `const` field.
"""
function introduction_field_name(statement; kwdef = false, mutable = false)
    mutable && Meta.isexpr(statement, :const, 1) && (statement = statement.args[1])
    statement = atomic_field(statement)
    statement isa Symbol && return statement
    args = ex_args(statement)
    Meta.isexpr(statement, :(::)) &&
        length(args) == 2 &&
        args[1] isa Symbol &&
        return args[1]
    if kwdef && Meta.isexpr(statement, :(=)) && length(args) == 2
        return introduction_field_name(args[1])
    end
    nothing
end

"""The local holding each introduced field's value: its name, so later defaults can
refer to it, or a fresh name when the field name cannot be read."""
introduced_value_names(introduced) =
    [write_only_name(f.name) ? gensym(f.name) : f.name for f in introduced]

"""Evaluate `body` with each introduced default bound to its value name in order.

Like `Base.@kwdef` defaults, each default sees the enclosing bindings and the
introduced fields before it. Its own and later field names are not bound yet, so
they keep their outer meaning, such as a global of that name.
"""
introduced_defaults(values, introduced, body) = Expr(
    :let,
    Expr(
        :block,
        (
            Expr(:(=), v, introduction_member_syntax(f.expr.args[2])) for
            (v, f) in zip(values, introduced)
        )...
    ),
    body
)

# A where binder named like the target shadows it in the signature.
function introduction_target_name(ex, target, bound)
    Meta.isexpr(ex, :curly) && return introduction_target_name(ex.args[1], target, bound)
    ex isa Symbol && return ex == target.name && !(ex in bound)
    if Meta.isexpr(ex, :.)
        return introduction_name(ex) == (target.modulepath..., target.name)
    end
    false
end

function introduction_target_argument(ex, target, bound)
    introduction_target_name(ex, target, bound) && return true
    Meta.isexpr(ex, :curly) &&
        length(ex.args) == 2 &&
        builtin_type_name(ex.args[1], bound) &&
        introduction_target_name(ex.args[2], target, bound)
end

"""Whether `sig` constructs `target`, and whether it belongs to `target`.

Ownership is judged on arguments present in every created method. The calls of a
receiver construct nothing and belong to `target` when the receiver has its type.
"""
function introduction_target(sig::IntroductionSignature, target)
    sig.call.kind === :callable &&
        return false, introduction_target_name(sig.call.name, target, sig.names)
    constructor = introduction_target_name(sig.callee, target, sig.names)
    constructor,
    constructor ||
        any(arg -> introduction_target_argument(arg, target, sig.names), sig.required)
end

function introduction_struct_head(ex)
    head = ex.args[2]
    Meta.isexpr(head, :(<:)) ? head.args[1] : head
end

"""The method definition that known wrappers `ex` define, or `nothing`.

Julia's `@doc` (also the parser's `Core.@doc` of `"doc" f(x) = ...`) evaluates the
definition it documents, and Base macros such as `@inline` only add metadata to the
definition they wrap. Nested wrappers are read through without being expanded.
Documented structs (handled by `documented_struct`), modules, signatures without a
definition, and wrappers ending in a call or a block, such as a callsite `@inline`, are
not unwrapped here.
"""
function wrapped_definition(ex)
    inner = definition_wrapper_inner(ex)
    # `@generated` wraps a method definition of the public function.
    isnothing(inner) && is_generated_marker(ex) && (inner = ex_args(ex)[end])
    isnothing(inner) && return nothing
    Meta.isexpr(inner, (:function, :(=))) ? inner : wrapped_definition(inner)
end

"""The method definition `ex`, bare or in known wrappers, or `nothing`."""
member_definition(ex) = Meta.isexpr(ex, (:function, :(=))) ? ex : wrapped_definition(ex)

"""Replace the definition inside the known wrappers `ex` by `f(definition)`."""
rewrap_definition(f, ex) =
    Meta.isexpr(ex, (:function, :(=))) ? f(ex) :
    Expr(:macrocall, ex_args(ex)[1:(end-1)]..., rewrap_definition(f, ex_args(ex)[end]))

# Look only in declaration containers. In particular, quoted syntax, local
# scopes, function bodies and the interior of other declarations are opaque.
# A method definition in known wrappers is visited as the bare one.
# `enter(space, name, position)` gives the collision space of the module
# declaration `name` at AST `position` in the enclosing `space`. Positions are
# those that `apply_introductions` gives the same declaration.
function introduction_declarations(
    visit,
    enter,
    ex,
    position,
    modulepath = (),
    space = (),
    availability = :always
)
    descend(child, index; path = modulepath, target = space, state = availability) =
        introduction_declarations(
            visit,
            enter,
            child,
            (position..., index),
            path,
            target,
            state
        )
    if ex isa Expr && ex.head in (:block, :toplevel)
        for (i, child) in enumerate(ex.args)
            descend(child, i)
        end
    elseif Meta.isexpr(ex, :global)
        for (i, child) in enumerate(ex.args)
            Meta.isexpr(child, (:function, :(=))) && descend(child, i)
        end
    elseif Meta.isexpr(ex, :module)
        o = module_args_offset(ex.args)
        name = ex.args[2+o]
        descend(
            ex.args[3+o],
            3+o;
            path = (modulepath..., name),
            target = enter(space, name, position)
        )
    elseif documented_module(ex) || documented_struct(ex)
        descend(ex.args[4], 4)
    elseif Meta.isexpr(ex, (:if, :elseif))
        # Unknown branches participate in collision checks. Only literal Boolean
        # conditions can prove a branch is taken or never defines its methods.
        for i = 2:length(ex.args)
            descend(ex.args[i], i; state = branch_availability(ex, i, availability))
        end
    elseif ex_isexpr(ex, :macrocall, 3) && is_base_macro(ex.args[1], Symbol("@static"))
        descend(ex.args[3], 3)
    else
        definition = wrapped_definition(ex)
        if !isnothing(definition)
            visit(definition, modulepath, space, false, availability)
        elseif kwdef_struct(ex)
            visit(ex_args(ex)[end], modulepath, space, true, availability)
        else
            visit(ex, modulepath, space, false, availability)
        end
        # The child of a literal `include` inside this syntax is evaluated at the
        # global scope of this module, whatever scope surrounds the call.
        for (n, (child, state)) in enumerate(runtime_includes!([], ex, availability))
            descend(child, (:include, n); state)
        end
    end
end

"""The `Bool` of a literal condition, or `nothing`. The parser wraps an `elseif`
condition in a block with its line; a block holding anything else is not a literal."""
function literal_condition(condition)
    condition isa Bool && return condition
    Meta.isexpr(condition, :block) || return nothing
    value = nothing
    for arg in condition.args
        arg isa LineNumberNode && continue
        isnothing(value) && arg isa Bool || return nothing
        value = arg
    end
    value
end

"""The availability of branch `i` of the `if` or `elseif` expression `ex`."""
function branch_availability(ex, i, availability)
    availability === :never && return :never
    literal = literal_condition(ex.args[1])
    isnothing(literal) && return :conditional
    literal == (i == 2) ? availability : :never
end

# Syntax that evaluates every subexpression it holds whenever it is evaluated.
const INCLUDE_STRICT_HEADS =
    (:block, :toplevel, :(=), :call, :tuple, :let, :local, :global, :const)

"""Push `(block, state)` to `found` for each runtime `StaticInclude` block in `ex`.

`state` is the availability of the call: unchanged through syntax that always
evaluates it, `:never` in a literally dead branch, and `:conditional` elsewhere, such
as in a function body, which runs only if called. Quoted syntax is data, and an inner
`StaticInclude` is found when its own block is read.
"""
function runtime_includes!(found, ex, availability)
    ex isa Expr && !(ex.head in (:quote, :inert)) || return found
    if is_static_include(ex)
        push!(found, (ex, availability))
    elseif ex.head in (:if, :elseif)
        runtime_includes!(found, ex.args[1], availability)
        for i = 2:length(ex.args)
            runtime_includes!(found, ex.args[i], branch_availability(ex, i, availability))
        end
    else
        strict =
            ex.head in INCLUDE_STRICT_HEADS &&
            !(ex.head === :(=) && method_signature(ex.args[1]))
        state = strict || availability === :never ? availability : :conditional
        foreach(arg -> runtime_includes!(found, arg, state), ex.args)
    end
    found
end

"""The callee of a method definition's signature, with its parameters, or `nothing`."""
function introduction_signature_callee(ex)
    signature = introduction_signature_call(ex)
    isnothing(signature) ? nothing : ex_args(signature)[1]
end

"""The callee named by a method definition's signature, or `nothing`."""
function introduction_constructor_callee(ex)
    callee = introduction_signature_callee(ex)
    Meta.isexpr(callee, :curly) ? ex_args(callee)[1] : callee
end

function introduction_constructor_shape(ex, name)
    callee = introduction_constructor_callee(ex)
    !isnothing(callee) && callee == name
end

# Base macros that never generate `new`; their arguments are still rewritten.
const INTRODUCTION_NEW_FREE_MACROS = Set(
    Symbol.((
        "@assert",
        "@boundscheck",
        "@debug",
        "@error",
        "@goto",
        "@inbounds",
        "@info",
        "@inline",
        "@label",
        "@noinline",
        "@nospecialize",
        "@show",
        "@specialize",
        "@views",
        "@warn"
    ))
)

new_callee(ex) = ex == :new || Meta.isexpr(ex, :curly) && ex_args(ex)[1] == :new

"""Append introduced defaults to every `new(...)` call in an inner constructor body.

Like Julia's lowering of `new`, the type is evaluated first, then each original
argument is evaluated and converted to its field type, in order. As with
`Base.@kwdef`, each default then sees the converted original fields and earlier
introduced fields by name.

Quoted syntax is data, except in the `\$` interpolations whose count reaches the
enclosing quote count: those run at construction and are rewritten too. `QuoteNode`
and `:inert` never interpolate.
"""
function introduce_new_defaults(
    definition,
    name,
    names,
    introduced;
    self = introduction_signature_callee(definition)
)
    fields = length(names)
    # Resolve the struct in its defining module, outside constructor-local bindings.
    # Keeping the signature intact also preserves named execution selection.
    type_name = Expr(
        :call,
        GlobalRef(Core, :getglobal),
        Expr(:macrocall, GlobalRef(Base, Symbol("@__MODULE__")), LineNumberNode(0)),
        QuoteNode(name)
    )
    self =
        Meta.isexpr(self, :curly) ? Expr(:curly, type_name, self.args[2:end]...) : type_name
    # A bare `new` constructs the receiver. Its parameters are read on entry, where
    # no local binding of the body can shadow them.
    receiver = self === type_name ? nothing : gensym(:receiver)
    receiver_read = false
    function rewrite(ex, depth = 0)
        ex isa Expr && ex.head != :inert || return ex
        if ex.head == :quote || depth > 0
            inner = ex.head == :quote ? depth + 1 : ex.head == :$ ? depth - 1 : depth
            return Expr(ex.head, map(arg -> rewrite(arg, inner), ex.args)...)
        elseif ex.head == :macrocall
            any(m -> is_base_macro(ex.args[1], m), INTRODUCTION_NEW_FREE_MACROS) ||
                introduction_error(
                    "cannot append fields to `new` calls that macro $(ex.args[1]) may generate in an inner constructor"
                )
        elseif ex.head == :call && new_callee(ex_args(ex)[1])
            constructor, arguments... = ex_args(ex)
            params =
                Meta.isexpr(constructor, :curly) ?
                map(rewrite, ex_args(constructor)[2:end]) : nothing
            args = map(rewrite, arguments)
            any(arg -> Meta.isexpr(arg, :...) || Meta.isexpr(arg, :parameters), args) &&
                introduction_error("cannot append fields to a splatted `new` call")
            length(args) == fields || introduction_error(
                "cannot append fields to a `new` call with $(length(args)) arguments; the struct has $fields fields"
            )
            # Without parameters, `new` constructs the type the constructor was called as.
            # The type and the arguments are evaluated in a block with hygienic
            # locals, so a variable they assign stays in the constructor's scope as in
            # native code; only the field names and the defaults are bound in a `let`.
            declare(temp, value) = Expr(:local, Expr(:(=), temp, value))
            type = gensym(:type)
            if isnothing(params)
                receiver_read |= !isnothing(receiver)
                typing = [declare(type, something(receiver, self))]
                callee = :new
            else
                ptemps = [gensym(:param) for _ in params]
                typing = [
                    (declare(t, p) for (t, p) in zip(ptemps, params))...,
                    declare(type, Expr(:curly, type_name, ptemps...))
                ]
                callee = Expr(:curly, :new, ptemps...)
            end
            temps = [gensym(n) for n in names]
            converting = map(enumerate(zip(temps, args))) do (i, (t, arg))
                field = gensym(:fieldtype)
                converted = Expr(
                    :if,
                    Expr(:call, GlobalRef(Core, :isa), t, field),
                    t,
                    Expr(:call, GlobalRef(Base, :convert), field, t)
                )
                (
                    declare(field, Expr(:call, GlobalRef(Core, :fieldtype), type, i)),
                    declare(t, arg),
                    Expr(:(=), t, converted)
                )
            end
            bindings =
                [Expr(:(=), n, t) for (n, t) in zip(names, temps) if !write_only_name(n)]
            values = introduced_value_names(introduced)
            return Expr(
                :block,
                typing...,
                Iterators.flatten(converting)...,
                Expr(
                    :let,
                    Expr(:block, bindings...),
                    introduced_defaults(
                        values,
                        introduced,
                        # A default may rebind a field name, as with `Base.@kwdef`.
                        ex_rebuild(
                            ex,
                            :call,
                            callee,
                            [write_only_name(n) ? t : n for (n, t) in zip(names, temps)]...,
                            values...
                        )
                    )
                )
            )
        end
        Expr(ex.head, map(rewrite, ex.args)...)
    end
    signature, body = ex_args(definition)
    rewritten = rewrite(body)
    if receiver_read
        rewritten = Expr(
            :block,
            Expr(:local, Expr(:(=), receiver, self)),
            (Meta.isexpr(rewritten, :block) ? rewritten.args : [rewritten])...
        )
    end
    ex_rebuild(definition, definition.head, signature, rewritten)
end

function introduction_field_type(statement)
    statement = nonconst_field(statement)
    args = ex_args(statement)
    length(args) == 2 || return :Any
    Meta.isexpr(statement, :(=)) ? introduction_field_type(args[1]) :
    Meta.isexpr(statement, :(::)) ? args[2] : :Any
end

"""Constructors with the original field count that fill introduced defaults.

They mirror the automatic constructors Julia defines for the original fields:
`S(fields...)`, `S(fields::Types...)` when some field is typed, and for a
parametric struct `S{P}(fields...)` and, when every parameter occurs in a field
type, `S(fields::Types...) where {P}`. Defaults are evaluated in order, like
`Base.@kwdef` defaults, and may refer to earlier fields. With `definitions = false`
only the methods with the source syntax, which give the keys, are built.
"""
function introduction_arity_constructors(
    head,
    fields,
    introduced;
    kwdef,
    definitions = true
)
    # The keyword constructor of `@kwdef` already accepts zero positional arguments.
    kwdef && isempty(fields) && return Expr[]
    Meta.isexpr(head, :(<:)) && (head = head.args[1])
    name, params = Meta.isexpr(head, :curly) ? (head.args[1], head.args[2:end]) : (head, [])
    names = [introduction_field_name(nonconst_field(field); kwdef) for field in fields]
    types = map(introduction_field_type, fields)
    # A field named like the type would hide it as an argument, and one named like
    # a type parameter cannot be an argument of a method with that parameter. So
    # the type is read into a temporary first and such fields are bound in a
    # nested `let`, which may shadow a static parameter. A write-only field name
    # is passed through its argument instead.
    binders = Set(map(binder_name, params))
    arguments =
        [n == name || n in binders || write_only_name(n) ? gensym(n) : n for n in names]
    renamed =
        definitions ?
        [
            Expr(:(=), n, a) for
            (n, a) in zip(names, arguments) if n !== a && !write_only_name(n)
        ] : []
    typed = [Expr(:(::), a, t) for (a, t) in zip(arguments, types)]
    values = definitions ? introduced_value_names(introduced) : []
    complete =
        definitions ?
        [
            [write_only_name(n) ? a : n for (n, a) in zip(names, arguments)]
            values
        ] : []
    function define(callee, args, binders, target = callee; copy = true, bindings = [])
        call = Expr(:call, callee, args...)
        signature =
            isempty(binders) ? call :
            Expr(:where, call, (copy ? deepcopy(binders) : binders)...)
        definitions || return Expr(:function, signature, Expr(:block))
        type = gensym(:type)
        Expr(
            :function,
            signature,
            Expr(
                :block,
                Expr(:(=), type, deepcopy(target)),
                Expr(
                    :let,
                    Expr(:block, bindings..., renamed...),
                    Expr(
                        :block,
                        introduced_defaults(
                            values,
                            introduced,
                            Expr(:call, type, complete...)
                        )
                    )
                )
            )
        )
    end
    if isempty(params)
        methods = Any[define(name, arguments, [])]
        # Julia skips the typed constructor when every field type evaluates to
        # `Any`, which the syntax cannot tell for `Core.Any` or an alias. The
        # struct is defined first, so its evaluated field types decide where
        # the definition is evaluated and annotate its arguments, without
        # evaluating the field type expressions again. Keys use the syntax.
        if any(!=(:Any), types)
            definitions || return push!(methods, define(name, typed, []))
            resolved = [
                Expr(:call, GlobalRef(Core, :fieldtype), name, i) for i in eachindex(types)
            ]
            untyped = [
                Expr(:call, GlobalRef(Core, :(===)), t, GlobalRef(Core, :Any)) for
                t in resolved
            ]
            condition = length(untyped) == 1 ? only(untyped) : Expr(:&&, untyped...)
            definition =
                define(name, [Expr(:(::), a, t) for (a, t) in zip(arguments, resolved)], [])
            push!(
                methods,
                GuardedArityConstructor(
                    define(name, typed, []),
                    Expr(:if, condition, nothing, definition)
                )
            )
        end
        return methods
    end
    used = Set{Symbol}()
    foreach(t -> collect_symbols!(used, t), types)
    vars = map(binder_name, params)
    target = Expr(:curly, name, vars...)
    # The struct is defined first, so the emitted methods read the bounds and
    # field types from it instead of evaluating their expressions again. The
    # bounds of a parameter are those of the struct applied to the earlier
    # parameters. A bound that the binder omits (`Union{}` below, `Any` above)
    # or that names an earlier parameter is the same in the struct and the
    # method, so it is written instead of read; evaluating it has no effect.
    # Keys use the syntax.
    corefield(x, f) = Expr(:call, GlobalRef(Core, :getfield), x, QuoteNode(f))
    earlier = allunique(vars) && !(name in vars)
    positions =
        definitions && earlier ? Dict(v => k for (k, v) in enumerate(vars)) : nothing
    # A binder whose bound names no earlier parameter has the same bound in any
    # application of the struct, so its unapplied variable has constant-size syntax.
    # A macro in a bound can expand to any name.
    names_earlier(ex, k) =
        ex isa Symbol ? 0 < get(positions, ex, 0) < k :
        ex isa Expr && (ex.head === :macrocall || any(a -> names_earlier(a, k), ex.args))
    independent(k, p) = earlier && !names_earlier(p, k)
    function resolved()
        map(enumerate(params)) do (k, p)
            v = vars[k]
            p isa Symbol && return v
            var() =
                k == 1 ? corefield(name, :var) :
                independent(k, p) ?
                Expr(
                    :call,
                    GlobalRef(Base, :getindex),
                    Expr(
                        :call,
                        GlobalRef(Core, :getfield),
                        Expr(:call, GlobalRef(Base, :unwrap_unionall), name),
                        QuoteNode(:parameters)
                    ),
                    k
                ) : corefield(Expr(:curly, name, vars[1:(k-1)]...), :var)
            bound(b, f) =
                earlier && b isa Symbol && 0 < get(positions, b, 0) < k ? b :
                corefield(var(), f)
            Meta.isexpr(p, :(<:)) && return Expr(:(<:), v, bound(p.args[2], :ub))
            Meta.isexpr(p, :(>:)) && return Expr(:(>:), v, bound(p.args[2], :lb))
            Expr(:comparison, corefield(var(), :lb), :<:, v, :<:, corefield(var(), :ub))
        end
    end
    method = define(target, arguments, params)
    # Like Julia's automatic inner constructor, the definition has its where
    # variables inside `Type`, `(self::(Type{S{P...}} where {P...}))(fields...)`,
    # and constructs the type it was called as. Julia matches that type as an
    # argument even for a where variable that has only a lower bound, which it
    # cannot match as a static parameter, and defining the outer constructor
    # after it stays fast for long chains of parameters. The where variables are
    # not static parameters of the method, so each parameter that a default
    # names is bound to that parameter of the constructed type, before the
    # fields that may shadow it.
    if definitions
        self = gensym(:self)
        named = Set{Symbol}()
        foreach(f -> collect_symbols!(named, f.expr.args[2]), introduced)
        parameter(k) = Expr(
            :call,
            GlobalRef(Base, :getindex),
            Expr(:call, GlobalRef(Core, :getfield), self, QuoteNode(:parameters)),
            k
        )
        bindings = [Expr(:(=), v, parameter(k)) for (k, v) in enumerate(vars) if v in named]
        signature = Expr(
            :(::),
            self,
            Expr(:where, Expr(:curly, GlobalRef(Core, :Type), target), resolved()...)
        )
        definition = define(signature, arguments, [], self; bindings)
    end
    methods = Any[definitions ? GuardedArityConstructor(method, definition) : method]
    # Like Julia's default outer constructor, construct with the parameters
    # inferred from the original arguments instead of inferring them again.
    # A parameter is inferred when it occurs in a field type or in the bound of
    # an inferred parameter (see `inferred_bound_names` for lower bounds).
    if length(used_binders!(used, params)) == length(params)
        method = define(name, typed, params, target)
        definitions || return push!(methods, method)
        fieldtypes = [
            Expr(:(::), a, Expr(:call, GlobalRef(Core, :fieldtype), target, i)) for
            (i, a) in enumerate(arguments)
        ]
        push!(
            methods,
            GuardedArityConstructor(
                method,
                define(name, fieldtypes, resolved(), target; copy = false)
            )
        )
    end
    methods
end

"""The keys of the keyword constructors that `Base.@kwdef` defines for a struct
with fields, recorded as declarations of `modulepath`.

Like Base, a struct `S` gets `S(; ...)` and a parametric `S{P <: B}` also
`S{P}(; ...) where {P <: B}`; both accept no positional arguments. The keys are
recorded for the bare name and the name qualified with the module path, the
spellings that construct the target. A key with unsupported syntax is left out,
since no introduction with that syntax passes its own signature check.
"""
function kwdef_constructor_keys(head, modulepath)
    Meta.isexpr(head, :(<:)) && (head = head.args[1])
    name, params = Meta.isexpr(head, :curly) ? (head.args[1], head.args[2:end]) : (head, [])
    callees = Any[name]
    isempty(modulepath) || push!(
        callees,
        foldl(
            (prefix, part) -> Expr(:., prefix, QuoteNode(part)),
            Base.tail((modulepath..., name));
            init = first(modulepath)
        )
    )
    table = IntroductionKeyTable()
    for callee in callees
        # Built lazily, as reading an unsupported binder raises.
        signatures = Function[()->Expr(:call, callee)]
        isempty(params) || push!(
            signatures,
            () -> Expr(
                :where,
                Expr(:call, Expr(:curly, callee, map(binder_name, params)...)),
                params...
            )
        )
        for signature in signatures
            definition = Expr(:function, signature(), Expr(:block))
            keys = try
                introduction_signature(definition).keys
            catch err
                err isa ArgumentError || rethrow()
                continue
            end
            # Messages show the keywords that the keys leave out.
            call = introduction_signature_call(definition)
            insert!(call.args, 2, Expr(:parameters, Expr(:..., :kwargs)))
            declaration = introduction_signature_record(definition)
            foreach(
                key -> record_introduction_key!(table, modulepath, key, declaration),
                keys
            )
        end
    end
    table
end

"""The message of an automatic constructor with `key` that a source constructor
replaces, for the struct `name`."""
automatic_replacement_message(
    name,
    key
) = "introduced fields give $name the automatic constructor $(introduction_key_string(key)), which a source constructor replaces"

"""The located error for an automatic constructor that a later source constructor
replaces: `prefix` locates it and ends with `Introduction: `. The message is
written only when `automatic_replacement_error` builds the error to throw."""
struct AutomaticReplacementError
    prefix::String
    name::Any
    key::Any
end

automatic_replacement_error(err::AutomaticReplacementError) =
    ArgumentError(err.prefix * automatic_replacement_message(err.name, err.key))

"""An original-arity constructor that is defined after its struct.

`method` has the source field types and gives the keys; `definition` is emitted.
"""
struct GuardedArityConstructor
    method::Expr
    definition::Expr
end

arity_constructor_method(c) = c isa GuardedArityConstructor ? c.method : c
arity_constructor_definition(c) = c isa GuardedArityConstructor ? c.definition : c

abstract type IntroductionConstructorPolicy end

struct AutomaticIntroductionConstructors <: IntroductionConstructorPolicy
    fields::Int
    function AutomaticIntroductionConstructors(fields::Int)
        fields >= 0 || throw(ArgumentError("constructor field count must be nonnegative"))
        new(fields)
    end
end

struct ExplicitIntroductionConstructors <: IntroductionConstructorPolicy end
struct UnknownIntroductionConstructors <: IntroductionConstructorPolicy end

function validate_introduction_constructor(
    policy::AutomaticIntroductionConstructors,
    types::Tuple,
    name::Symbol
)::Nothing
    introduction_covers(types, policy.fields) && introduction_error(
        "constructor arity $(policy.fields) may overwrite automatic constructors for $name"
    )
    nothing
end

validate_introduction_constructor(
    ::ExplicitIntroductionConstructors,
    ::Tuple,
    ::Symbol
)::Nothing = nothing

# The errors that an unclassified constructor of a struct gives its introductions.
const UNCLASSIFIED_FIELDS = "fields cannot be introduced into a struct with unclassified constructors"
unclassified_constructors(name) = "cannot classify existing constructors for $name"

function validate_introduction_constructor(
    ::UnknownIntroductionConstructors,
    ::Tuple,
    name::Symbol
)::Nothing
    introduction_error(unclassified_constructors(name))
end

"""The body facts of one struct definition, shared within one `introduce` call.

`signatures` holds, per body statement, the signature of an inner constructor,
the `ArgumentError` its unsupported syntax raised, or `nothing` for any other
statement.
"""
struct IntroductionStructAnalysis
    kwdef::Bool
    statements::Vector{Any}
    signatures::Vector{Any}
    fields::Vector{Any}
    names::Vector{Symbol}
    policy::IntroductionConstructorPolicy
end

# The forms `Base.Docs` reads as field docs; Julia never takes them as fields or
# constructors, and they stay in the struct body.
field_doc(statement) =
    statement isa String ||
    Meta.isexpr(statement, :string) ||
    Meta.isexpr(statement, :macrocall) && statement.args[1] === Symbol("@doc_str")

"""Analyze a struct body once; `constructor(statement, signature)` sees each inner constructor in order."""
function introduction_struct_analysis(ex, name; kwdef = false, constructor = nothing)
    statements = top_statements(ex.args[3]; root = true)
    signatures = Vector{Any}(nothing, length(statements))
    fields = Any[]
    names = Symbol[]
    inner = false
    unknown = false
    for (i, statement) in enumerate(statements)
        (statement isa LineNumberNode || field_doc(statement)) && continue
        field = introduction_field_name(statement; kwdef, mutable = ex.args[1] === true)
        if !isnothing(field)
            push!(fields, statement)
            push!(names, field)
        elseif (
            definition = member_definition(statement);
            !isnothing(definition) && introduction_constructor_shape(definition, name)
        )
            # A constructor in known wrappers is classified as the bare one.
            inner = true
            signature = try
                introduction_signature(definition)
            catch err
                err isa ArgumentError || rethrow()
                unknown = true
                err
            end
            signatures[i] = signature
            isnothing(constructor) || constructor(definition, signature)
        else
            # A macro or other unclassified declaration can hide fields/constructors.
            unknown = true
        end
    end
    policy =
        unknown ? UnknownIntroductionConstructors() :
        inner ? ExplicitIntroductionConstructors() :
        AutomaticIntroductionConstructors(length(fields))
    IntroductionStructAnalysis(kwdef, statements, signatures, fields, names, policy)
end

# A streaming loader retains only finite signature facts, never executable ASTs
# or module objects. Ordinary weave calls still receive a fresh context.
# Signature tables map (space, generic, where bounds) to positional types.
# The tables record where a signature comes from: `source` holds the source
# methods read so far, with `definite_source` and `conditional_source` separating
# unconditional definitions from unresolved branches; `generated` holds introduced
# methods, explicit or
# original-arity, and `introduced` only the explicit ones, with which a later source
# method collides at any overlap. `later_source` holds source methods that a
# streaming loader will read after the current statement. They are not checked yet, but omit an
# original-arity constructor as an earlier source method does, so the later
# method is defined once instead of overwriting it. `automatic` holds the
# automatic constructors that introduced fields gave a struct; a later source
# method with one of their keys is rejected as an earlier one is, with the
# error of `automatic_errors`. `classified` maps a target whose fields or
# constructors were introduced on the classification of its constructors to the
# error an earlier unclassified constructor would have raised; a later one is
# rejected with it. The keyword constructor of a `@kwdef` struct is keyed per
# struct when its introductions are checked (`kwdef_constructor_keys`) and is
# not recorded here, so later source methods may still replace it as in Julia.
#
# The tables are keyed by collision space instead of module path. Evaluating a
# module declaration replaces any module of that name, so each declaration has its
# own space: the enclosing space followed by `(name, n)` for the `n`-th declaration
# of `name` in it. `modules` counts the declarations in source order, across the
# statements of a streaming loader; the same syntax object at two places is two
# declarations. The top level is the space `()`. Selection, generator targets and
# messages keep the module path.
struct IntroductionCollisionContext
    source::IntroductionKeyTable
    definite_source::IntroductionKeyTable
    conditional_source::IntroductionKeyTable
    generated::IntroductionKeyTable
    introduced::IntroductionKeyTable
    later_source::IntroductionKeyTable
    automatic::IntroductionKeyTable
    automatic_errors::Vector{Tuple{Any, Any, AutomaticReplacementError}}
    targets::Set{Any}
    unknown_constructors::Set{Any}
    # `(modulepath, name)` of functions with a source method whose keys are unknown.
    unknown_functions::Set{Any}
    classified::Dict{Any, ArgumentError}
    # The module declarations seen so far per `(enclosing space, name)`.
    modules::Dict{Any, Int}
end
IntroductionCollisionContext() = IntroductionCollisionContext(
    IntroductionKeyTable(),
    IntroductionKeyTable(),
    IntroductionKeyTable(),
    IntroductionKeyTable(),
    IntroductionKeyTable(),
    IntroductionKeyTable(),
    IntroductionKeyTable(),
    Tuple{Any, Any, AutomaticReplacementError}[],
    Set{Any}(),
    Set{Any}(),
    Set{Any}(),
    Dict{Any, ArgumentError}(),
    Dict{Any, Int}()
)

"""Record the supported source signatures of statements read after the current one.

Definite definitions enter `later_source`; unresolved branches enter
`conditional_source`. Collisions are checked when their statements are introduced.
"""
function record_later_introduction_source!(context, statements)
    later = IntroductionCollisionContext()
    # Later module declarations continue the count, as when they are introduced.
    merge!(later.modules, context.modules)
    for ex in statements
        try
            record_introduction_declarations!(later, Any[ex], nothing)
        catch err
            # The statement reports its own error when it is introduced.
            err isa ArgumentError || rethrow()
        end
    end
    for (group, recorded) in later.definite_source.declared
        foreach(
            types ->
                record_introduction_types!(context.later_source.declared, group, types),
            recorded isa IntroductionKeys ? [recorded.fixed..., recorded.varargs...] :
            recorded
        )
    end
    for (group, recorded) in later.conditional_source.declared
        foreach(
            types -> record_introduction_types!(
                context.conditional_source.declared,
                group,
                types
            ),
            recorded isa IntroductionKeys ? [recorded.fixed..., recorded.varargs...] :
            recorded
        )
    end
    nothing
end

"""The Aspects of a weave, given to `introduce` so that its selection index can also
select for them; `index` and `queries` are that index and its query cache, or `nothing`."""
mutable struct SharedSelection
    aspects::Vector{Aspect}
    index::Any
    queries::Any
end
SharedSelection(aspects) = SharedSelection(aspects, nothing, nothing)

"""Expand introductions once, keeping one output slot per original statement.

`observer` receives each planned constructor through `observe_introduction_constructor`.
With a `SharedSelection`, the selection index of `original` is kept in it when `original`
is returned unchanged and the index can also select for its Aspects.
"""
function introduce(
    original,
    introductions;
    collision_context = nothing,
    observer = nothing,
    shared::Union{Nothing, SharedSelection} = nothing
)
    isempty(introductions) && isnothing(collision_context) && return original
    context =
        isnothing(collision_context) ? IntroductionCollisionContext() : collision_context
    selections = introduction_selections(original, introductions, shared)
    # Nothing is selected by registrations evaluated on the index: nothing changes and,
    # with a fresh context, nothing recorded below can collide. A streaming context
    # still records the source for later statements.
    isnothing(collision_context) &&
        all(selection -> isnothing(selection) || isempty(selection), selections) &&
        !any_object_selected(original, introductions) &&
        return original
    # The index describes `original` only while it is returned unchanged.
    isnothing(shared) || (shared.index = shared.queries = nothing)
    # Even without introductions, a streaming context records the source for
    # introductions added to a live vector before a later statement.
    analyses = isempty(introductions) ? nothing : IdDict{Any, IntroductionStructAnalysis}()
    spaces = record_introduction_declarations!(context, original, analyses)
    isempty(introductions) && return original
    apply_introductions(
        original,
        introductions,
        selections,
        context,
        analyses,
        spaces,
        observer
    )
end

"""Whether the single-object pointcut `pc` selects the struct `ex` named `name`."""
object_selects(pc::PointcutObject, ex, name) =
    pc.flag == ex.args[1] && (
        isnothing(pc.pattern) ||
        (pc.pattern isa Symbol ? pc.pattern == name : occursin(pc.pattern, string(name)))
    )

"""Whether a single-object pointcut of `introductions` selects a struct of `original`.

Every struct outside quoted syntax counts, so that a selected struct in unsupported
syntax still reaches its error.
"""
function any_object_selected(original, introductions)
    pointcuts = PointcutObject[
        intro.pointcut for intro in introductions if intro.pointcut isa PointcutObject
    ]
    isempty(pointcuts) && return false
    for ex in original
        object_selected(ex, pointcuts) && return true
    end
    false
end

function object_selected(ex, pointcuts::Vector{PointcutObject})
    ex isa Expr && !(ex.head in (:quote, :inert)) || return false
    if ex.head === :struct
        name = definition_name(ex.args[2])
        for pc in pointcuts
            object_selects(pc, ex, name) && return true
        end
    end
    for arg in ex.args
        object_selected(arg, pointcuts) && return true
    end
    false
end

"""Whether `plan` extracts no kind of node that `base` does not, beyond nodes named
in it."""
named_plan(plan, base) = all(
    name -> !getfield(plan, name) || getfield(base, name),
    (
        :call_any,
        :ref_any,
        :zero_index,
        :operations,
        :assign_any,
        :func,
        :loop,
        :mod,
        :strct
    )
)

# Select once from original source, before generated methods can affect scopes.
function introduction_selections(original, introductions, shared = nothing)
    pointcuts =
        [intro.pointcut for intro in introductions if !(intro.pointcut isa PointcutObject)]
    isempty(pointcuts) && return Any[nothing for _ in introductions]
    plan = WalkPlan()
    all(pc -> plan_pointcut!(plan, pc), pointcuts) || (plan = nothing)
    zero_index_reads = any(reads_zero_index, pointcuts)
    operations = any(selects_operations, pointcuts)
    default_arguments = any(selects_default_arguments, pointcuts)
    # The index also selects for the Aspects when it has exactly their opt-in
    # occurrences and is the index the weaver would build: XML for Aspects that need
    # it, or a plan that covers theirs by extracting only named nodes more. Any wider
    # extraction is wasted whenever introductions change the input, and selecting
    # planned Aspects on XML can take longer than their own walk.
    shares =
        !isnothing(shared) &&
        !isempty(shared.aspects) &&
        zero_index_reads == aspects_read_zero_index(shared.aspects) &&
        operations == aspects_select_operations(shared.aspects) &&
        default_arguments == aspects_select_default_arguments(shared.aspects)
    if shares
        wanted = walk_plan(shared.aspects)
        shares =
            isnothing(plan) ? isnothing(wanted) :
            !isnothing(wanted) && named_plan(wanted, plan)
        shares && !isnothing(plan) && walk_plan(shared.aspects, plan)
    end
    index = structure_index(
        Expr(:toplevel, original...);
        plan,
        zero_index_reads,
        operations,
        default_arguments
    )
    queries =
        !isnothing(index.doc) ? Dict{Any, Vector{EzXML.Node}}() : Dict{Any, Vector{Int}}()
    if shares
        shared.index = index
        shared.queries = queries
    end
    [
        !(intro.pointcut isa PointcutObject) ?
        first.(selected_occurrences(index, intro.pointcut, queries)) : nothing for
        intro in introductions
    ]
end

"""Record the targets and supported source signatures of `original` in `context`.

Source methods are checked against earlier introductions. Struct analyses are
kept in `analyses` (unless `nothing`) for this call only. Returns the collision
space of each module declaration by its AST position.
"""
function record_introduction_declarations!(context, original, analyses)
    declarations = Tuple{Any, Tuple, Bool, Symbol}[]
    spaces = Dict{Tuple, Tuple}()
    function enter(space, name, position)
        key = (space, name)
        n = context.modules[key] = get(context.modules, key, 0) + 1
        spaces[position] = (space..., (name, n))
    end
    for (i, ex) in enumerate(original)
        introduction_declarations(enter, ex, (i,)) do node, _, space, kwdef, availability
            push!(declarations, (node, space, kwdef, availability))
        end
    end
    for (node, space) in declarations
        Meta.isexpr(node, :struct) &&
            push!(context.targets, (space, definition_name(node.args[2])))
    end
    for (node, space, kwdef, availability) in declarations
        if node isa Expr && node.head in (:function, :(=))
            signature = try
                introduction_signature(node)
            catch err
                err isa ArgumentError || rethrow()
                err
            end
            record_source_signature!(context, node, space, signature, availability)
        elseif Meta.isexpr(node, :struct)
            analysis = introduction_struct_analysis(
                node,
                definition_name(node.args[2]);
                kwdef,
                constructor = (statement, signature) -> record_source_signature!(
                    context,
                    statement,
                    space,
                    signature,
                    availability
                )
            )
            isnothing(analyses) || (analyses[node] = analysis)
        end
    end
    spaces
end

function record_source_signature!(context, ex, space, signature, availability = :always)
    availability === :never && return
    # A call of `Type{T}` has the keys of the constructor definition of its method.
    constructor = introduction_type_call_constructor(ex)
    if !isnothing(constructor)
        signature = try
            introduction_signature(constructor)
        catch err
            err isa ArgumentError || rethrow()
            err
        end
    end
    analyzed = something(constructor, ex)
    if signature isa ArgumentError
        # Constructors are classified on the supported syntax only.
        target = (space, introduction_constructor_callee(analyzed))
        if target in context.targets
            # Checked before the statement is evaluated, so nothing is overwritten.
            haskey(context.classified, target) && throw(context.classified[target])
            push!(context.unknown_constructors, target)
        end
        signature = try
            introduction_signature(analyzed; destructuring = true)
        catch err
            err isa ArgumentError || rethrow()
            record_unknown_function!(context, analyzed, space)
            return
        end
    end
    declaration = introduction_signature_record(ex)
    for key in signature.keys
        conflict = introduction_conflict(context.introduced, space, key)
        # An original-arity constructor has a fixed arity. A vararg source method is a
        # separate Julia method that may call it, so only an equal fixed key replaces it.
        isnothing(conflict) &&
            !introduction_vararg(last(key)) &&
            (conflict = introduction_conflict(context.generated, space, key))
        isnothing(conflict) || introduction_collision_error(
            "source method collides with an earlier introduction $(introduction_key_string(key))",
            ex,
            conflict
        )
        isnothing(introduction_conflict(context.automatic, space, key)) ||
            reject_automatic_replacement(context, space, key)
        record_introduction_key!(context.source, space, key, declaration)
        availability === :always &&
            record_introduction_key!(context.definite_source, space, key, declaration)
        availability === :conditional &&
            record_introduction_key!(context.conditional_source, space, key, declaration)
    end
end

"""The constructor definition `T(...)` or `T{...}(...)` of the method that the source
definition `ex` defines as a call of `Type{T}` or `Type{T{...}}`, or `nothing`.

Julia defines the same method for both. `T` is a name or `A.B` that no where binder
shadows, and `Type` is the builtin (`builtin_type_name`). Other receivers, such as
`Type{<:T}` or `Type{T} where {T}`, are calls of other methods. The result shares the
arguments and body of `ex` and is only analyzed.
"""
function introduction_type_call_constructor(ex)
    binders = Any[]
    call = introduction_signature_call(ex; binders)
    isnothing(call) && return nothing
    callee, arguments... = ex_args(call)
    Meta.isexpr(callee, :(::)) || return nothing
    receiver = ex_args(callee)
    length(receiver) == 1 ||
        length(receiver) == 2 && receiver[1] isa Symbol ||
        return nothing
    type = receiver[end]
    Meta.isexpr(type, :curly) || return nothing
    parameters = ex_args(type)
    length(parameters) == 2 || return nothing
    constructed = parameters[2]
    name = Meta.isexpr(constructed, :curly) ? ex_args(constructed)[1] : constructed
    try
        introduction_name(name)
    catch err
        err isa ArgumentError || rethrow()
        return nothing
    end
    bound = Symbol[]
    for binder in binders
        parts = parse_where_parameter(binder)
        (isnothing(parts) || parts.name == name) && return nothing
        push!(bound, parts.name)
    end
    builtin_type_name(parameters[1], bound) || return nothing
    function rebuild(signature)
        signature === call && return Expr(:call, constructed, arguments...)
        parts = ex_args(signature)
        Expr(ex_head(signature), rebuild(parts[1]), parts[2:end]...)
    end
    args = ex_args(ex)
    Expr(ex.head, rebuild(args[1]), args[2:end]...)
end

"""The original key and, when its unused binders differ, its empty-vararg key."""
function introduction_key_forms(key)
    group, types = key
    tail = introduction_vararg(types) ? introduction_empty_tail(group, types) : nothing
    isnothing(tail) ? (key,) : (key, tail)
end

"""Whether two keys overlap, including empty tails, without building a key table."""
function introduction_keys_overlap(recorded, queries)
    any(introduction_key_forms(recorded)) do (group, types)
        any(queries) do (other, arguments)
            isequal(group, other) && !isnothing(introduction_overlap(arguments, types))
        end
    end
end

"""Throw the error recorded for an automatic constructor that the key replaces."""
function reject_automatic_replacement(context, space, key)
    queries = introduction_key_forms(key)
    for (path, automatic, err) in context.automatic_errors
        path == space || continue
        introduction_keys_overlap(automatic, queries) &&
            throw(automatic_replacement_error(err))
    end
end

"""The `introduction_key_name` that the keys of the method definition `ex` would
have, read from its callee alone, or `nothing`.

A receiver names the calls of its type when the type is a name, `A.B` or `T{...}`
of one that no where binder shadows. Other callees, and receivers of other types or
of `Type{T}`, name nothing that an introduction can extend.
"""
function introduction_function_name(ex)
    binders = Any[]
    callee = introduction_signature_callee(ex)
    isnothing(callee) && return nothing
    receiver = Meta.isexpr(callee, :(::)) && !isempty(ex_args(callee))
    if receiver
        introduction_signature_call(ex; binders)
        type = ex_args(callee)[end]
        while Meta.isexpr(type, :where) && !isempty(ex_args(type))
            append!(binders, ex_args(type)[2:end])
            type = ex_args(type)[1]
        end
        Meta.isexpr(type, :curly) && ex_args(type)[1] == :Type && return nothing
        callee = Meta.isexpr(type, :curly) ? ex_args(type)[1] : type
        for binder in binders
            parts = parse_where_parameter(binder)
            !isnothing(parts) && parts.name == callee && return nothing
        end
    else
        Meta.isexpr(callee, :curly) && (callee = ex_args(callee)[1])
    end
    name = try
        introduction_name(callee)
    catch err
        err isa ArgumentError || rethrow()
        return nothing
    end
    receiver ? (:callable, name) : name
end

"""Record that the function named by `ex` has a source method without known keys.

A method whose callee names no function that an introduction can extend
(`introduction_function_name`) is skipped.
"""
function record_unknown_function!(context, ex, space)
    name = introduction_function_name(ex)
    isnothing(name) && return
    (space, name) in context.generated.names && introduction_error(
        "source method of $(introduction_function_label(name)) cannot be checked against an earlier introduction"
    )
    push!(context.unknown_functions, (space, name))
    nothing
end

"""Apply `introductions` to `original` after its declarations were recorded.

`spaces` holds the collision space of each module declaration by its AST position,
as `record_introduction_declarations!` returned it.
"""
function apply_introductions(
    original,
    introductions,
    selections,
    context,
    analyses,
    spaces,
    observer = nothing
)
    source = context.source
    generated = context.generated
    unknown_constructors = context.unknown_constructors
    unknown_functions = context.unknown_functions
    # An original-arity constructor stands in for an automatic one. A source
    # method with the same key had already replaced that one, so it is omitted;
    # so is one that a later source method would replace. Returns the status that
    # `observe_introduction_constructor` receives and the method's keys.
    function keep_constructor!(method, space)
        key = try
            only(introduction_signature(arity_constructor_method(method)).keys)
        catch err
            # Unsupported field type syntax: keep the method without a key.
            err isa ArgumentError || rethrow()
            return :planned_unchecked, ()
        end
        group, types = key
        types in get(context.definite_source.declared, (space, group), ()) &&
            return :omitted_source, (key,)
        types in get(context.later_source.declared, (space, group), ()) &&
            return :omitted_later_source, (key,)
        types in get(context.conditional_source.declared, (space, group), ()) &&
            introduction_error(
                "fields cannot be introduced when an original-arity constructor is conditionally defined"
            )
        definition = arity_constructor_method(method)
        conflict = introduction_conflict(generated, space, key)
        isnothing(conflict) || introduction_collision_error(
            "original-arity constructor collides with an earlier introduction $(introduction_key_string(key))",
            definition,
            conflict
        )
        record_introduction_key!(generated, space, key, definition)
        :planned, (key,)
    end
    # A registration with a selection is only asked about the positions it selects.
    function matches(registration, intro, ex, name, position)
        pc = intro.pointcut
        !(pc isa PointcutObject) || object_selects(pc, ex, name)
    end
    # Registrations by the position they select: `heads` gives the first entry of a
    # list in registration order, linked through `next_entry`. Exact object names
    # have separate buckets; partial and unrestricted names remain shared candidates.
    selected_count = 0
    for (registration, intro) in enumerate(introductions)
        intro.pointcut isa PointcutObject ||
            (selected_count += length(selections[registration]))
    end
    heads = sizehint!(Dict{Tuple, Int}(), selected_count)
    entry_registration = sizehint!(Int[], selected_count)
    next_entry = sizehint!(Int[], selected_count)
    object_registrations = Int[]
    named_registrations = Dict{Tuple{Bool, Symbol}, Vector{Int}}()
    for registration = length(introductions):-1:1
        pc = introductions[registration].pointcut
        if pc isa PointcutObject
            registrations =
                pc.pattern isa Symbol ?
                get!(() -> Int[], named_registrations, (pc.flag, pc.pattern)) :
                object_registrations
            push!(registrations, registration)
        else
            for position in selections[registration]
                # A position selected twice (e.g. by both sides of `|`) is kept once.
                head = get(heads, position, 0)
                head != 0 && entry_registration[head] == registration && continue
                push!(entry_registration, registration)
                push!(next_entry, head)
                heads[position] = length(entry_registration)
            end
        end
    end
    reverse!(object_registrations)
    foreach(reverse!, values(named_registrations))
    # The registrations that may select the struct at `position`, in registration
    # order. The buffer is reused: callers finish iterating before the next call.
    buffer = Int[]
    function candidates(position, flag, name)
        empty!(buffer)
        named = get(named_registrations, (flag, name), ())
        entry = get(heads, position, 0)
        i = j = 1
        while i <= length(object_registrations) || j <= length(named)
            registration =
                if j > length(named) ||
                   i <= length(object_registrations) && object_registrations[i] < named[j]
                    value = object_registrations[i]
                    i += 1
                    value
                else
                    value = named[j]
                    j += 1
                    value
                end
            while entry != 0 && entry_registration[entry] < registration
                push!(buffer, entry_registration[entry])
                entry = next_entry[entry]
            end
            push!(buffer, registration)
        end
        while entry != 0
            push!(buffer, entry_registration[entry])
            entry = next_entry[entry]
        end
        buffer
    end
    reached = Set{Tuple}()
    # `space` is the collision space of the module path `modulepath`.
    function expand(ex, modulepath, space, position)
        if ex isa Expr && ex.head in (:block, :toplevel)
            return Expr(
                ex.head,
                (
                    expand(child, modulepath, space, (position..., i)) for
                    (i, child) in enumerate(ex.args)
                )...
            )
        elseif Meta.isexpr(ex, :module)
            o = module_args_offset(ex.args)
            return ex_rebuild(
                ex,
                :module,
                ex.args[1:(2+o)]...,
                expand(
                    ex.args[3+o],
                    (modulepath..., ex.args[2+o]),
                    spaces[position],
                    (position..., 3 + o)
                )
            )
        elseif documented_module(ex)
            # The docstring stays on the module; its body is expanded as a module body.
            return ex_rebuild(
                ex,
                :macrocall,
                ex.args[1:3]...,
                expand(ex.args[4], modulepath, space, (position..., 4))
            )
        elseif documented_struct(ex)
            # The docstring stays on the struct; methods go beside the annotation.
            st, additions =
                expand_declaration(ex.args[4], modulepath, space, (position..., 4))
            wrapped = ex_rebuild(ex, :macrocall, ex.args[1:3]..., st)
        elseif kwdef_struct(ex) || Meta.isexpr(ex, :struct)
            wrapped, additions = expand_declaration(ex, modulepath, space, position)
        else
            return ex
        end
        # The block holds the struct and the introduced definitions only; its value
        # is the last definition, which the documentation states.
        isempty(additions) ? wrapped : Expr(:block, wrapped, additions...)
    end
    function expand_declaration(ex, modulepath, space, position)
        kwdef_struct(ex) || return expand_struct(ex, modulepath, space, position, false)
        # `@kwdef` keeps its macro and tags; the struct is its last argument.
        args = ex_args(ex)
        inner = length(args)
        st, additions =
            expand_struct(args[inner], modulepath, space, (position..., inner), true)
        ex_rebuild(ex, :macrocall, args[1:(inner-1)]..., st), additions
    end
    function expand_struct(ex, modulepath, space, position, kwdef)
        push!(reached, position)
        name = definition_name(ex.args[2])
        target = nothing
        analysis = nothing
        policy = nothing
        additions = Expr[]
        located(registration, pc, err) = ArgumentError(
            "Introduction registration $registration ($(pointcut_location(pc))) for $(join((modulepath..., name), '.')): $(err.msg)"
        )
        rethrow_located(err, registration, pc) =
            err isa ArgumentError ? throw(located(registration, pc, err)) : rethrow()
        # A streaming loader reads later source constructors after this struct; an
        # unclassified one is rejected with the error it would have raised here.
        classified!(registration, message) = get!(context.classified, (space, name)) do
            located(
                registration,
                introductions[registration].pointcut,
                ArgumentError("Introduction: $message")
            )
        end
        outputs = []
        for registration in candidates(position, ex.args[1], name)
            intro = introductions[registration]
            pc = intro.pointcut
            matches(registration, intro, ex, name, position) || continue
            if isnothing(target)
                target = (; name, modulepath)
                analysis = get(analyses, ex, nothing)
                (isnothing(analysis) || analysis.kwdef != kwdef) &&
                    (analysis = introduction_struct_analysis(ex, name; kwdef))
                policy = analysis.policy
                (space, name) in unknown_constructors &&
                    (policy = UnknownIntroductionConstructors())
            end
            try
                output = introduction_outputs(
                    intro.generator(copy_introduction_target(name, ex, modulepath))
                )
                push!(outputs, (registration, intro, output))
            catch err
                rethrow_located(err, registration, pc)
            end
        end
        isnothing(target) && return ex, additions
        # Fields and the supertype change the struct before any constructor check.
        head = ex.args[2]
        body = ex.args[3]
        supertype_from = nothing
        original_fields = analysis.fields
        # Built at the first introduced field; method-only outputs never need it.
        field_names = nothing
        introduced_fields = IntroducedField[]
        field_from = 0
        for (registration, intro, out) in outputs
            pc = intro.pointcut
            try
                for supertype in out.supertypes
                    isnothing(supertype_from) || introduction_error(
                        "supertype collides with registration $supertype_from"
                    )
                    Meta.isexpr(head, :(<:)) &&
                        introduction_error("struct $name already declares a supertype")
                    supertype_from = registration
                    head = Expr(:(<:), head, deepcopy(supertype.expr))
                end
                for field in out.fields
                    policy isa UnknownIntroductionConstructors &&
                        introduction_error(UNCLASSIFIED_FIELDS)
                    kwdef &&
                        policy isa ExplicitIntroductionConstructors &&
                        introduction_error(
                            "fields cannot be introduced into a Base.@kwdef struct with inner constructors"
                        )
                    isnothing(field_names) && (field_names = Set{Symbol}(analysis.names))
                    field.name in field_names && introduction_error(
                        "field $(field.name) collides with an existing or introduced field"
                    )
                    push!(field_names, field.name)
                    push!(introduced_fields, field)
                    field_from == 0 && (field_from = registration)
                end
            catch err
                rethrow_located(err, registration, pc)
            end
        end
        field_from == 0 || classified!(field_from, UNCLASSIFIED_FIELDS)
        if !isempty(introduced_fields)
            try
                # A plain struct declares the field without its default.
                declarations = [
                    kwdef ? introduction_member_syntax(field.expr) :
                    copy_introduction_syntax(field.expr.args[1]) for
                    field in introduced_fields
                ]
                if policy isa ExplicitIntroductionConstructors
                    any(
                        !isnothing(sig) && generated_macro(s) for
                        (s, sig) in zip(analysis.statements, analysis.signatures)
                    ) && introduction_error(
                        "fields cannot be introduced into a struct with generated inner constructors"
                    )
                    statements = [
                        isnothing(sig) ? s :
                        rewrap_definition(
                            d -> introduce_new_defaults(
                                d,
                                name,
                                analysis.names,
                                introduced_fields;
                                self = sig.callee
                            ),
                            s
                        ) for (s, sig) in zip(analysis.statements, analysis.signatures)
                    ]
                    body = Expr(:block, statements..., declarations...)
                else
                    # A source constructor with the new arity would replace an
                    # automatic constructor that the original-arity ones call.
                    # A streaming loader checks later source methods against
                    # the recorded automatic constructors when it reads them.
                    replaced = Tuple{Any, AutomaticReplacementError}[]
                    # Only the keys of the automatic constructors are used.
                    automatic = introduction_arity_constructors(
                        ex.args[2],
                        [
                            original_fields;
                            [field.expr.args[1] for field in introduced_fields]
                        ],
                        IntroducedField[];
                        kwdef,
                        definitions = false
                    )
                    # The message is written when it is thrown, as a long key is
                    # costly to print.
                    prefix = nothing
                    for method in automatic
                        keys = try
                            introduction_signature(arity_constructor_method(method)).keys
                        catch err
                            err isa ArgumentError || rethrow()
                            continue
                        end
                        for key in keys
                            isnothing(introduction_conflict(source, space, key)) ||
                                introduction_error(automatic_replacement_message(name, key))
                            isnothing(prefix) && (
                                prefix = located(
                                    field_from,
                                    introductions[field_from].pointcut,
                                    ArgumentError("Introduction: ")
                                ).msg
                            )
                            push!(
                                replaced,
                                (key, AutomaticReplacementError(prefix, name, key))
                            )
                        end
                    end
                    for (key, err) in replaced
                        record_introduction_key!(context.automatic, space, key)
                        push!(context.automatic_errors, (space, key, err))
                    end
                    calls =
                        isnothing(observer) ? nothing :
                        introduction_arity_delegate(
                            ex.args[2],
                            analysis.names,
                            introduced_fields
                        )
                    for method in introduction_arity_constructors(
                        ex.args[2],
                        original_fields,
                        introduced_fields;
                        kwdef
                    )
                        status, keys = keep_constructor!(method, space)
                        observe_introduction_constructor(
                            observer,
                            field_from,
                            modulepath,
                            name,
                            :original_arity,
                            arity_constructor_method(method),
                            keys,
                            calls,
                            method isa GuardedArityConstructor,
                            status
                        )
                        status in (:planned, :planned_unchecked) &&
                            push!(additions, arity_constructor_definition(method))
                    end
                    policy = AutomaticIntroductionConstructors(
                        policy.fields + length(introduced_fields)
                    )
                    body = Expr(:block, body.args..., declarations...)
                end
            catch err
                rethrow_located(err, field_from, introductions[field_from].pointcut)
            end
        end
        st =
            head === ex.args[2] && body === ex.args[3] ? ex :
            ex_rebuild(ex, :struct, ex.args[1], head, body)
        # `@kwdef` defines its keyword constructor for the fields after introduction.
        # Unclassified constructors already reject every constructor introduction.
        protect_keyword =
            kwdef &&
            !(policy isa UnknownIntroductionConstructors) &&
            !(isempty(original_fields) && isempty(introduced_fields))
        keyword = nothing
        for (registration, intro, out) in outputs
            pc = intro.pointcut
            try
                for method in out.methods
                    definition = member_definition(method)
                    sig = introduction_signature(definition)
                    constructor, owned = introduction_target(sig, target)
                    if Meta.isexpr(sig.callee, :curly) && !constructor
                        introduction_error(
                            "curly callee must construct the selected target"
                        )
                    end
                    owned || introduction_error(
                        sig.call.kind === :callable ?
                        "callable receiver must have selected type $name" :
                        "method must annotate a positional argument with selected type $name"
                    )
                    if constructor && protect_keyword && isnothing(keyword)
                        keyword = kwdef_constructor_keys(ex.args[2], modulepath)
                    end
                    for key in sig.keys
                        conflict =
                            constructor && !isnothing(keyword) ?
                            introduction_conflict(keyword, modulepath, key) : nothing
                        isnothing(conflict) || introduction_collision_error(
                            "constructor $(introduction_key_string(key)) may overwrite the keyword constructor of Base.@kwdef struct $name",
                            definition,
                            conflict
                        )
                        constructor &&
                            validate_introduction_constructor(policy, key[2], name)
                        conflict = introduction_conflict(source, space, key)
                        isnothing(conflict) || introduction_collision_error(
                            "method collides with supported source signature $(introduction_key_string(key))",
                            definition,
                            conflict
                        )
                        conflict = introduction_conflict(generated, space, key)
                        isnothing(conflict) || introduction_collision_error(
                            "method collides with an earlier introduction $(introduction_key_string(key))",
                            definition,
                            conflict
                        )
                    end
                    constructor &&
                        classified!(registration, unclassified_constructors(name))
                    callee_name = introduction_key_name(first(sig.keys))
                    (space, callee_name) in unknown_functions && introduction_error(
                        "function $(introduction_function_label(callee_name)) has a source method whose signature cannot be checked"
                    )
                    declaration = introduction_signature_record(definition)
                    for key in sig.keys
                        record_introduction_key!(generated, space, key, declaration)
                        record_introduction_key!(
                            context.introduced,
                            space,
                            key,
                            declaration
                        )
                    end
                    push!(additions, method)
                    constructor && observe_introduction_constructor(
                        observer,
                        registration,
                        modulepath,
                        name,
                        :introduced,
                        definition,
                        sig.keys,
                        nothing,
                        false,
                        :planned
                    )
                end
            catch err
                rethrow_located(err, registration, pc)
            end
        end
        st, additions
    end
    expanded = [expand(ex, (), (), (i,)) for (i, ex) in enumerate(original)]
    # Structs nested in other syntax (e.g. `if` or a macro other than `@kwdef`) cannot receive methods
    # beside them; reject a matching introduction instead of dropping it silently.
    function reject_unreached(ex, position)
        ex isa Expr && !(ex.head in (:quote, :inert)) || return
        if ex.head == :struct && !(position in reached)
            name = definition_name(ex.args[2])
            for registration in candidates(position, ex.args[1], name)
                intro = introductions[registration]
                matches(registration, intro, ex, name, position) || continue
                pc = intro.pointcut
                introduction_error(
                    "registration $registration ($(pointcut_location(pc))) selects $name at AST position $position, which is nested in unsupported syntax; define the struct at module or block level"
                )
            end
        end
        for (i, child) in enumerate(ex.args)
            reject_unreached(child, (position..., i))
        end
    end
    foreach(((i, ex),) -> reject_unreached(ex, (i,)), enumerate(original))
    expanded
end

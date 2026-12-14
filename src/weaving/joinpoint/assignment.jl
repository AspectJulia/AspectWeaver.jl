
@defparam struct JoinPointAssignment <: JoinPoint
    pointcut::Pointcut
    original_full_expr::Expr
    name::Union{Nothing, Symbol}
    referers::Vector{Referer}
    original_value_expr::Any
end

export JoinPointAssignment

JoinPointAssignmentArray = JoinPointAssignment
export JoinPointAssignmentArray

JoinPointAssignmentStruct = JoinPointAssignment
export JoinPointAssignmentStruct



function need_preresolveargs(::JoinPointParamAssignment)
    true
end

function preresolve(
    param::JoinPointParamAssignment,
    st::Expr,
    withargs::Bool,
    prefix::Symbol
)
    withargs || return ([], [], ex_unwrap(st), [])
    declare_temporaries(preresolve_assignment(param, st, prefix))
end

function preresolve_assignment(param::JoinPointParamAssignment, st, prefix)
    lhs, rhs = ex_args(st)
    value = gensym(prefix)
    if any(r -> r isa DestructuringReferer, param.referers)
        # Destructuring: the original targets receive the evaluated value natively,
        # so element indices keep Julia's order, after the RHS and earlier elements.
        info = destructuring_info(param.referers)
        return ([], [Expr(:(=), value, rhs)], Expr(:(=), lhs, value), [info, value])
    end
    parts = parse_ref(lhs)
    length(parts) == 1 ||
        throw(ArgumentError("WithArgs does not support this assignment target: $lhs"))
    name, referers = parts[1]
    if any(a -> a isa GlobalTypedAssignment, ex_rawargs(st))
        # Julia declares a global's type, evaluating it, before it evaluates the RHS.
        declaration = Expr(:global, Expr(:(::), name, lhs.args[2]))
        info = generate_reference_precall(referers, name, prefix)[3]
        pre = [declaration, Expr(:(=), value, rhs)]
        return ([], pre, Expr(:(=), name, value), [info, value])
    end
    asserted = !isempty(referers) && ex_isexpr(lhs, :(::), 2) ? lhs.args[2] : nothing
    isnothing(asserted) || (lhs = lhs.args[1])
    isempty(referers) || ((name, referers) = reference_target(lhs))
    if !isempty(referers) &&
       last(referers) isa IndexReferer &&
       any(e -> Meta.isexpr(e, :(...)), last(referers).refexpr)
        return preresolve_splat_assignment(name, referers, rhs, prefix; asserted)
    end
    if !isnothing(asserted)
        # A typed reference LHS checks its old value before evaluating the RHS.
        pre, target, info = generate_reference_precall(referers, name, prefix)
        oldtarget, writetarget = update_targets(target, name, referers)
        append!(pre, [Expr(:(::), oldtarget, asserted), Expr(:(=), value, rhs)])
        return ([], pre, Expr(:(=), writetarget, value), [info, value])
    end
    if length(referers) > 1 &&
       last(referers) isa IndexReferer &&
       contains_symbol(last(referers).refexpr, (:end,))
        # With `end` in an index, Julia evaluates a non-name object first so that
        # `lastindex` reads it, then the RHS, then the indices.
        pre, object, refs = generate_reference_precall(referers[1:(end-1)], name, prefix)
        saved = gensym(prefix)
        push!(pre, Expr(:(=), saved, object), Expr(:(=), value, rhs))
        indexpre, target, indexrefs =
            generate_reference_precall(referers[end:end], saved, prefix)
        info = Expr(:vect, refs.args..., indexrefs.args...)
        return ([], [pre; indexpre], Expr(:(=), target, value), [info, value])
    end
    pre, target, info = generate_reference_precall(referers, name, prefix)
    isempty(referers) && (target = lhs)
    # Julia evaluates a computed object of a field target (`arr[i].b = rhs`) before
    # the RHS. Otherwise the RHS comes first: indexed targets evaluate the object and
    # indices afterwards, and a plain `x.b` reads `x` after the RHS.
    object_first = length(referers) > 1 && last(referers) isa FieldReferer
    pre = object_first ? [pre; Expr(:(=), value, rhs)] : [Expr(:(=), value, rhs); pre]
    ([], pre, Expr(:(=), target, value), [info, value])
end

"""The errors of `preresolve(param, st, true, prefix)`, without building its code.
Every target form other than destructuring lowers its steps and indices as
`generate_reference_precall`, so their checks are the same."""
function validate_withargs(param::JoinPointParamAssignment, st::Expr)
    lhs, rhs = ex_args(st)
    any(r -> r isa DestructuringReferer, param.referers) &&
        return validate_destructuring_info(param.referers)
    parts = parse_ref(lhs)
    length(parts) == 1 ||
        throw(ArgumentError("WithArgs does not support this assignment target: $lhs"))
    name, referers = parts[1]
    validate_reference_precall(referers, name)
end

"""Reference information of a destructured target. Its indices are evaluated by the
assignment itself, after the Advice, so each one is reported as `nothing`."""
destructuring_info(referers) = Expr(
    :vect,
    [referer_info(destructuring_kind(r), destructuring_value(r)) for r in referers]...
)

destructuring_value(r::Union{TupleReferer, RestReferer}) = r.nth
destructuring_value(r::FieldReferer) = r.refname
destructuring_value(r::PropertyReferer) = QuoteNode(r.name)
destructuring_value(::Referer) = nothing # an index; `destructuring_kind` rejects others

destructuring_kind(::TupleReferer) = :tuple
destructuring_kind(::PropertyReferer) = :property
destructuring_kind(::RestReferer) = :rest
destructuring_kind(::FieldReferer) = :field
destructuring_kind(::IndexReferer) = :index

"""Keep Julia's distinct splatted-LHS evaluation and iteration boundaries."""
function preresolve_splat_assignment(
    name,
    referers,
    rhs,
    prefix;
    op = nothing,
    asserted = nothing,
    timing = nothing
)
    preceding = referers[1:(end-1)]
    exprs = last(referers).refexpr
    basepre, object, refs = generate_reference_precall(preceding, name, prefix)
    if !isempty(preceding)
        saved = gensym(prefix)
        push!(basepre, Expr(:(=), saved, object))
        object = saved
    end
    # Unlike ordinary indexed assignment, native splatted assignment evaluates
    # index expressions before the RHS, but expands the iterator at each access.
    indexpre = Any[]
    indices = lower_indices!(indexpre, exprs, object, prefix)
    positional, keywords = split_keyword_indices(indices)
    expanded, accessobject, value = gensym(prefix), gensym(prefix), gensym(prefix)
    oldvalue = gensym(prefix)
    # A computed object comes first if an index mentions `end` (or, for an update,
    # `begin`), even as a keyword name. Otherwise an update evaluates it after the
    # indices, and an assignment after the RHS, unless a `begin` is resolved against
    # it: Julia then evaluates it at that index, and again for the setter, which
    # this evaluates once.
    reads_old = !isnothing(op) || !isnothing(asserted)
    rhspre = reads_old ? [] : [Expr(:(=), value, rhs)]
    pre = if isnothing(op) && !isnothing(asserted)
        [basepre; indexpre]
    elseif contains_symbol(exprs, isnothing(op) ? (:end,) : (:begin, :end))
        [basepre; indexpre; rhspre]
    elseif isnothing(op)
        # `lower_indices!` saves one statement for each index.
        at = findfirst(e -> resolves_bound(index_value(e), (:begin,)), exprs)
        isnothing(at) ? [indexpre; rhspre; basepre] :
        [indexpre[1:(at-1)]; basepre; indexpre[at:end]; rhspre]
    else
        [indexpre; basepre]
    end
    # The getter expands the iterator and runs `getindex` after the operator read.
    operator = isnothing(op) ? nothing : update_operator!(pre, op, prefix, true, timing)
    push!(
        pre,
        Expr(:(=), accessobject, object),
        Expr(:(=), expanded, Expr(:tuple, positional...))
    )
    if reads_old
        old = Expr(:ref, accessobject, Expr(:(...), expanded), keywords...)
        isnothing(asserted) || (old = Expr(:(::), old, asserted))
        push!(pre, Expr(:(=), oldvalue, old), Expr(:(=), value, rhs))
    end
    info = Expr(:vect, refs.args..., index_info(expanded, keywords))
    if isnothing(op)
        base = Expr(
            :(=),
            isnothing(asserted) ?
            Expr(:ref, accessobject, Expr(:(...), expanded), keywords...) :
            Expr(:ref, object, indices...),
            value
        )
        return ([], pre, base, [info, value])
    end
    # Native update expands the original iterator again for the setter. Reading
    # a simple root here also preserves rebinding by the RHS or operator.
    base =
        Expr(:(=), Expr(:ref, object, indices...), Expr(:call, operator, oldvalue, value))
    ([], pre, base, [info, value, QuoteNode(op)])
end

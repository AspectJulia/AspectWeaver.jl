@defparam struct JoinPointReferenceAssignment <: JoinPoint
    pointcut::Pointcut
    original_full_expr::Expr
    name::Union{Nothing, Symbol}
    referers::Vector{Referer}
    original_value_expr::Any
    op::Symbol
end

export JoinPointReferenceAssignment

function need_preresolveargs(::JoinPointParamReferenceAssignment)
    true
end


function preresolve(
    param::JoinPointParamReferenceAssignment,
    st::Expr,
    withargs::Bool,
    prefix::Symbol;
    timing = nothing
)
    withargs || return ([], [], ex_unwrap(st), [])
    declare_temporaries(preresolve_update(param, st, prefix, timing))
end

function preresolve_update(param::JoinPointParamReferenceAssignment, st, prefix, timing)
    lhs, rhs = ex_args(st)
    # As in Julia, `target::T op= rhs` asserts the old value before the RHS and
    # writes the plain target.
    asserted = ex_isexpr(lhs, :(::), 2) ? lhs.args[2] : nothing
    isnothing(asserted) || (lhs = lhs.args[1])
    assert_old(old) = isnothing(asserted) ? old : Expr(:(::), old, asserted)
    if Meta.isexpr(lhs, :tuple)
        # As Julia lowers `(x, y) += rhs`: read the old tuple, then the RHS, and
        # destructure the result into the same variables.
        destructured_variables(lhs) || throw(
            ArgumentError("WithArgs supports destructuring update of plain variables only")
        )
        oldvalue, value = gensym(prefix), gensym(prefix)
        pre = []
        op = update_operator!(pre, param.op, prefix, may_run_code(asserted, rhs), timing)
        append!(pre, [Expr(:(=), oldvalue, assert_old(lhs)), Expr(:(=), value, rhs)])
        base = Expr(:(=), lhs, Expr(:call, op, oldvalue, value))
        info = destructuring_info(param.referers)
        return ([], pre, base, [info, value, QuoteNode(param.op)])
    end
    name, referers = reference_target(lhs)
    if !isempty(referers) &&
       last(referers) isa IndexReferer &&
       any(e -> Meta.isexpr(e, :(...)), last(referers).refexpr)
        return preresolve_splat_assignment(
            name,
            referers,
            rhs,
            prefix;
            op = param.op,
            asserted,
            timing
        )
    end
    pre, target, info = generate_reference_precall(referers, name, prefix)
    oldtarget, writetarget = if isempty(referers)
        lhs, lhs
    else
        update_targets(target, name, referers)
    end
    oldvalue, value = gensym(prefix), gensym(prefix)
    op = update_operator!(
        pre,
        param.op,
        prefix,
        may_run_code(oldtarget, asserted, rhs),
        timing
    )
    append!(pre, [Expr(:(=), oldvalue, assert_old(oldtarget)), Expr(:(=), value, rhs)])
    base = Expr(:(=), writetarget, Expr(:call, op, oldvalue, value))
    ([], pre, base, [info, value, QuoteNode(param.op)])
end

"""
The operator of an update whose target's object and indices are in `pre`.

As for calls, Julia 1.10 reads an uncaptured local or global operator at the call,
after the RHS, and later series read it before the old value. `timing` is
`update_operator_timing` of a complete program; without it, 1.10 reads late. When
`evaluates`, that is, user code can run between the two reads and rebind it, an
early read is saved in `pre`; otherwise the call reads it as before.
"""
function update_operator!(pre, op, prefix, evaluates, timing = nothing)
    early =
        isnothing(timing) ? call_timing_profile() !== :late_uncaptured : timing === :early
    (evaluates && early) || return op
    read = gensym(prefix)
    push!(pre, Expr(:(=), read, op))
    read
end

"""
When Julia 1.10 reads the operator `op` of an update in the lexical `scope` of a
complete program: a captured (boxed) local before the old value, an uncaptured
local or a global after the RHS. An enclosing scope the analysis cannot prove
keeps the later read, as for fragment input.
"""
function update_operator_timing(op, scope)
    owner = call_binding_owner(scope, op)
    isnothing(owner) && return :late
    current = scope
    while !isnothing(current)
        current.unsafe && return :late
        current = current.parent
    end
    op in owner.captured ? :early : :late
end

"""Whether evaluating any of `exs` can run code other than reading a name."""
may_run_code(exs...) =
    any(ex -> !(ex isa Union{Symbol, GlobalRef} || call_inert_operand(ex)), exs)

"""The old-value and write targets of an update of the lowered reference `target`.
As Julia's lowering, the computed object and indices are evaluated once, while a
variable object and variable indices are read again at each access."""
function update_targets(target, name, referers)
    step = last(referers)
    object = length(referers) == 1 && name isa Symbol ? name : target.args[1]
    step isa FieldReferer &&
        return (Expr(:., object, step.refname), Expr(:., object, step.refname))
    lowered = target.args[2:end]
    reread(e) = e isa Symbol && !(e in (:begin, :end, :(:)))
    indices = [
        reread(e) ? e :
        Meta.isexpr(e, :kw) && reread(e.args[2]) ? Expr(:kw, e.args[1], e.args[2]) : index for (e, index) in zip(step.refexpr, lowered)
    ]
    (Expr(:ref, object, lowered...), Expr(:ref, object, indices...))
end

"""Whether a destructuring target holds only variables, possibly in nested tuples."""
destructured_variables(ex) =
    ex isa Symbol && ex != :_ ||
    Meta.isexpr(ex, :tuple) &&
    !isempty(ex_args(ex)) &&
    all(destructured_variables, ex_args(ex))

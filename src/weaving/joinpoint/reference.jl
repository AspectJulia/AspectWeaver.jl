
@defparam struct JoinPointReference <: JoinPoint
    pointcut::Pointcut
    original_full_expr::Expr
    name::Union{Nothing, Symbol}
    referers::Vector{Referer}
end

export JoinPointReference

JoinPointReferenceArray = JoinPointReference
export JoinPointReferenceArray

JoinPointReferenceStruct = JoinPointReference
export JoinPointReferenceStruct


function need_preresolveargs(::JoinPointParamReference)
    true
end

function preresolve(
    param::JoinPointParamReference,
    st::Expr,
    withargs::Bool,
    prefix::Symbol
)
    native = ex_unwrap(st)
    withargs || return ([], [], native, [])
    parts = parse_ref(native)
    length(parts) == 1 || throw(ArgumentError("WithArgs requires one reference target"))
    name, referers = reference_steps(native)
    pre, base, info = generate_reference_precall(referers, name, prefix)
    declare_temporaries(([], pre, base, [info]))
end

# WithArgs validation. Each check mirrors the errors of the matching `preresolve`, in
# its order, but builds no temporaries or code.

function validate_withargs(param::JoinPointParamReference, st::Expr)
    parts = parse_ref(st)
    length(parts) == 1 || throw(ArgumentError("WithArgs requires one reference target"))
    name, referers = parts[1]
    validate_reference_precall(referers, name)
end

function validate_withargs(param::JoinPointParamReferenceAssignment, st::Expr)
    lhs, rhs = ex_args(st)
    ex_isexpr(lhs, :(::), 2) && (lhs = lhs.args[1])
    if Meta.isexpr(lhs, :tuple)
        destructured_variables(lhs) || throw(
            ArgumentError("WithArgs supports destructuring update of plain variables only")
        )
        return validate_destructuring_info(param.referers)
    end
    name, referers = only(parse_ref(lhs))
    # A splatted index lowers its steps and indices as `generate_reference_precall`.
    validate_reference_precall(referers, name)
    splat =
        !isempty(referers) &&
        last(referers) isa IndexReferer &&
        any(e -> Meta.isexpr(e, :(...)), last(referers).refexpr)
    # `update_targets` then reads the value of each keyword index.
    if !splat && !isempty(referers) && last(referers) isa IndexReferer
        for e in last(referers).refexpr
            e isa Symbol || !Meta.isexpr(e, :kw) || e.args[2]
        end
    end
    nothing
end

"""The errors of `generate_reference_precall(referers, name, prefix)`."""
function validate_reference_precall(referers, name)
    first_step =
        isnothing(name) && !isempty(referers) && first(referers) isa Unresolved ? 2 : 1
    for i = first_step:length(referers)
        ref = referers[i]
        if ref isa IndexReferer
            validate_lowered_indices(ref.refexpr)
        elseif !(ref isa FieldReferer)
            throw(ArgumentError("WithArgs does not support reference form $(typeof(ref))"))
        end
    end
    nothing
end

"""The errors of `lower_indices!` on the index expressions `exprs`."""
function validate_lowered_indices(exprs)
    for ex in exprs
        raw = index_value(ex)
        raw == :(:) || validate_index_bounds(raw)
    end
    nothing
end

"""The errors of `lower_index_bounds`, which reads these arguments in this order."""
function validate_index_bounds(@nospecialize(ex))
    if ex == :begin || ex == :end
    elseif Meta.isexpr(ex, :ref)
        validate_index_bounds(ex.args[1])
    elseif Meta.isexpr(ex, :kw)
        ex.args[1]
        validate_index_bounds(ex.args[2])
    elseif ex isa Expr && !(ex.head in (:quote, :inert))
        for arg in ex.args
            validate_index_bounds(arg)
        end
    end
    nothing
end

"""The errors of `destructuring_info(referers)`."""
function validate_destructuring_info(referers)
    for r in referers
        destructuring_kind(r)
    end
    nothing
end

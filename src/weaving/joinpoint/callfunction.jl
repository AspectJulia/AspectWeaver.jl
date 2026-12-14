@defparam struct JoinPointCallFunction <: JoinPoint
    pointcut::Pointcut
    original_full_expr::Expr
    name::NameSyntax
    referers::Vector{Referer}
    original_arg_exprs::Array
end

export JoinPointCallFunction

need_preresolveargs(::JoinPointParamCallFunction) = true

function call_parts(st)
    head, args = ex_parse(st)
    if head == :do
        call = args[1]
        do_target(call) === :call ||
            throw(ArgumentError("WithArgs requires an ordinary call in a do block"))
        callargs = ex_args(call)
        kwargs = filter(a -> Meta.isexpr(a, :parameters), callargs[2:end])
        positional = filter(a -> !Meta.isexpr(a, :parameters), callargs[2:end])
        return callargs[1], [kwargs; [args[2]]; positional]
    elseif head == :call
        lowering_only_callee(args[1]) && throw(
            ArgumentError(
                "WithArgs call advice does not support $(args[1]), whose callee and arguments are lowering syntax rather than values"
            )
        )
        return args[1], args[2:end]
    end
    throw(ArgumentError("WithArgs call advice does not support call form $head"))
end

# Lowering consumes these callees and their literal arguments; they cannot be passed
# through an Advice frame as ordinary values.
const LOWERING_ONLY_CALLEES = (:ccall, :cglobal, :llvmcall)

lowering_only_callee(f) =
    (f isa Symbol ? f : compiler_qualified_name(f)) in LOWERING_ONLY_CALLEES

"""Whether call or do-block syntax `st` calls a bare `new` or `new{...}` as written.

Inside a struct body this is the lowering form that builds the object, not a call of a
value; elsewhere, and for a qualified `M.new`, it is an ordinary call."""
function new_call_syntax(st)
    ex_isexpr(st, :do) && (st = get(ex_args(st), 1, nothing))
    ex_isexpr(st, :call) && !isempty(ex_args(st)) && new_callee(ex_args(st)[1])
end

"""Whether `advices` at a call need a call frame, which passes the callee as a value:
contextual or runtime Around Advice, or a dynamic guard (`guarded`)."""
call_frame_advices(advices::Advices, guarded::Bool) =
    guarded || advices.around isa AdviceAround || advices_have_context(advices)

constructor_new_error(position) = ArgumentError(
    "WithArgs, Around, dynamic guards and control-flow entries do not support constructor `new` at AST position $position; " *
    "inside a struct body `new` is lowering syntax rather than a callable value, so use Advice without a call frame or select the constructor's execution"
)

function call_frame_symbols(prefix)
    (
        callee = Symbol(prefix, "#callee"),
        args = Symbol(prefix, "#args"),
        kwargs = Symbol(prefix, "#kwargs")
    )
end

# Interned only for literal powers.
literal_power_symbol(prefix) = Symbol(prefix, "#literal")

"""The exponent of a literal power `x ^ n`, or `nothing`.

Julia lowers `^` with an `Int` literal exponent to `Base.literal_pow(^, x, Val(n))`,
reading whatever `^` is bound to; a do block is the base `x`. Other exponents, keywords
and splats call `^` itself.
"""
function literal_power_exponent(callee, operands)
    callee === :^ && length(operands) == 2 || return nothing
    any(a -> Meta.isexpr(a, (:parameters, :(...))), operands) && return nothing
    operands[2] isa Int ? operands[2] : nothing
end

"""The exponent of the literal power at call joinpoint `param`, or `nothing`."""
literal_power_exponent(param::JoinPointParamCallFunction) =
    literal_power_exponent(call_parts(param.original_full_expr)...)

# A frame of a literal power binds `#literal` to `Val(n)` while the call is still the
# literal power, and to `nothing` once an Around proceed replaced its operands so that
# the exponent is no longer that literal (or keywords were added). Advice still reads
# the logical operands `(x, n)`.
@inline literal_power_call(f, ::Val{n}, args, kwargs) where {n} =
    Base.literal_pow(f, args[1], Val(n))
@inline literal_power_call(f, ::Nothing, args, kwargs) = f(args...; kwargs...)

"""The literal state after a proceed replaces the operands with `(args, kwargs)`."""
literal_power_after(::Nothing, args, kwargs) = nothing
literal_power_after(literal::Val{n}, args, kwargs) where {n} =
    args isa Tuple{Any, Int} && isempty(kwargs) && args[2] === n ? literal : nothing

"""The operands of a binary `lhs |> rhs` call, or `nothing`."""
function pipe_operands(st)
    args = ex_args(st)
    ex_head(st) == :call && length(args) == 3 && args[1] == :(|>) || return nothing
    any(a -> ex_head(a) == :parameters, args) && return nothing
    (args[2], args[3])
end

"""The `(base, steps)` of the callee chain `ex` as written, or `nothing` without an index.

Pointcuts match the referers of `parse_ref`, which skips type assertions. The frame
rebuilds the callee from these steps instead: the index and field steps of `parse_ref`
and each `ReferenceAssertion` at its position, outermost last, over the base expression
(a name or a computed value). Assertions are not references reported to Advice."""
function indexed_callee_steps(ex)
    parts = parse_ref(ex)
    parts isa Vector && length(parts) == 1 && any(r -> r isa IndexReferer, parts[1][2]) ||
        return nothing
    reference_steps(ex)
end

"""Whether `param` is the logical `rhs(lhs)` call that extract adds for `lhs |> rhs`."""
pipe_rhs_joinpoint(param, st) =
    !isnothing(pipe_operands(st)) && length(param.original_arg_exprs) == 1

"""How the frame of a call joinpoint evaluates the call, and what it tells Advice.

The frame evaluates `callee` and `operands` natively at the caller's scope. An indexed
callee chain (`callee_chain`) or indexed pipe right-hand side (`rhs_chain`) is resolved
in its native position as `(value, refs)`. The frame still calls `|>` itself, so `|>`
dispatch and evaluation are native; for the logical right-hand call (`pipe_rhs`) only the
information given to Advice describes the selected call. `indexed` tells whether the
Advice target is an indexed callee, whose index values come from the frame. `literal`
is the exponent of a literal power, which the frame calls as Julia lowers it.
"""
struct CallPlan
    callee::Any
    operands::Vector{Any}
    callee_chain::Any
    rhs_chain::Any
    pipe_rhs::Bool
    indexed::Bool
    literal::Union{Nothing, Int}
end

struct CapturedCallee
    value::Any
    refs::Vector{Any}
end

captured_reference_info(refs; tuple_refs = false) = begin
    present = Expr(
        :call,
        GlobalRef(Base, :filter),
        GlobalRef(@__MODULE__, :present_reference),
        Expr(:tuple, refs...)
    )
    tuple_refs ? present : Expr(:call, GlobalRef(Base, :collect), present)
end

present_reference(ref) = !isnothing(ref)

function callee_frame(capture::CapturedCallee, prefix; tuple_refs = false)
    value = gensym(prefix)
    Expr(
        :block,
        Expr(:(=), value, capture.value),
        Expr(:tuple, value, captured_reference_info(capture.refs; tuple_refs))
    )
end

callee_frame(chain::Tuple, prefix; tuple_refs = false) =
    indexed_callee_frame(chain..., prefix; tuple_refs)

function call_plan(param::JoinPointParamCallFunction, st; captures = nothing)
    callee, operands = call_parts(st)
    chain(ex) =
        !isnothing(captures) && haskey(captures, ex) ? captures[ex] :
        indexed_callee_steps(ex)
    callee_chain = chain(callee)
    pipe = pipe_operands(st)
    pipe_rhs = pipe_rhs_joinpoint(param, st)
    CallPlan(
        callee,
        operands,
        callee_chain,
        isnothing(pipe) ? nothing : chain(pipe[2]),
        pipe_rhs,
        !pipe_rhs && !isnothing(callee_chain),
        literal_power_exponent(callee, operands)
    )
end

"""The callable that the frame of `plan` calls, as resolved once by the frame.

An indexed callee is framed as `(callable, refs)` (`indexed_callee_frame`); the call and
a `RuntimeTarget` guard read the callable through this one expression."""
call_frame_target(plan::CallPlan, prefix) =
    plan.indexed ? Expr(:ref, call_frame_symbols(prefix).callee, 1) :
    call_frame_symbols(prefix).callee

function preresolve(
    param::JoinPointParamCallFunction,
    st::Expr,
    withargs::Bool,
    prefix::Symbol;
    plan = nothing,
    typed = false,
    tuple_refs = false
)
    withargs || return ([], [], ex_unwrap(st), [])
    isnothing(plan) && (plan = call_plan(param, st))
    symbols = call_frame_symbols(prefix)
    rhs = plan.pipe_rhs
    rhs_indexed = !isnothing(plan.rhs_chain)
    indexed = plan.indexed
    callee = call_frame_target(plan, prefix)
    values =
        rhs_indexed ?
        Any[Expr(:ref, symbols.args, 1), Expr(:ref, Expr(:ref, symbols.args, 2), 1)] :
        Any[Expr(:(...), symbols.args)]
    base =
        isnothing(plan.literal) ?
        Expr(:call, callee, Expr(:parameters, Expr(:(...), symbols.kwargs)), values...) :
        Expr(
            :call,
            GlobalRef(@__MODULE__, :literal_power_call),
            callee,
            literal_power_symbol(prefix),
            symbols.args,
            symbols.kwargs
        )
    runtime_refs =
        indexed ? Expr(:ref, symbols.callee, 2) :
        rhs && rhs_indexed ? Expr(:ref, Expr(:ref, symbols.args, 2), 2) : nothing
    refs =
        isnothing(runtime_refs) ?
        Expr(
            :vect,
            [
                referer_info(:field, r.refname) for
                r in param.referers if r isa FieldReferer
            ]...
        ) : runtime_refs
    if typed
        # A typed-only frame (`tuple_refs`) already resolved its references as a Tuple.
        refs =
            isnothing(runtime_refs) ? Expr(:tuple, refs.args...) :
            tuple_refs ? refs : Expr(:call, GlobalRef(Base, :Tuple), refs)
    end
    args =
        rhs ? Expr(:tuple, Expr(:ref, symbols.args, 1)) :
        rhs_indexed ? Expr(:tuple, values...) : symbols.args
    info = Expr(
        :tuple,
        Expr(
            :(=),
            :args,
            typed ? args : Expr(:call, GlobalRef(@__MODULE__, :mutable_call_args), args)
        ),
        Expr(
            :(=),
            :kargs,
            typed ? Expr(:call, GlobalRef(Base, :NamedTuple), symbols.kwargs) :
            Expr(:call, GlobalRef(@__MODULE__, :mutable_call_kargs), symbols.kwargs)
        )
    )
    ([], [], base, [refs, info])
end

mutable_call_args(args) = collect(args)
# `collect` reads a heterogeneous Tuple by a runtime index, which boxes the Tuple.
# Short Tuples are unrolled with constant indices into the same `Vector{eltype}`.
@inline function mutable_call_args(args::Tuple)
    length(args) > 16 && return collect(args)
    values = Vector{eltype(args)}(undef, length(args))
    ntuple(i -> (@inbounds values[i] = args[i]; nothing), Val(length(args)))
    values
end

mutable_call_kargs(kwargs) = Dict(kwargs)

"""The empty, read-only dictionary shared by every `:mutable` call without keywords.

It is built while compiling and embedded in the code, so a call does not allocate it.
Empty `Base.ImmutableDict`s of one type are `===`, so every call shares it without a
cache. Writing to it throws instead of changing the keywords that later calls receive.
"""
@generated shared_empty_kargs(::Type{K}, ::Type{V}) where {K, V} =
    :($(Base.ImmutableDict{K, V}()))

# Constant keyword indices avoid boxing heterogeneous values during iteration.
# Bound expansion to keep large keyword signatures on the generic constructor.
@inline function mutable_call_kargs(
    kwargs::Base.Pairs{K, V, I, N}
) where {K, V, I, N <: NamedTuple}
    length(kwargs) > 16 && return Dict(kwargs)
    isempty(kwargs) && return shared_empty_kargs(K, V)
    result = Dict{K, V}()
    sizehint!(result, length(kwargs))
    ntuple(i -> (result[keys(kwargs)[i]] = values(kwargs)[i]; nothing), Val(length(kwargs)))
    result
end

"""Resolve the steps of a callee chain (`indexed_callee_steps`) with native index
argument/splat evaluation order and each type assertion in its written position.

The references are a Tuple when `tuple_refs` (typed-only Advice), else a Vector to
which a `:mutable` Advice may add elements that a later `:typed` Advice observes."""
function indexed_callee_frame(source, steps, prefix; tuple_refs = false)
    setup = Any[]
    refs = Any[]
    object = gensym(prefix)
    push!(setup, Expr(:(=), object, source))
    for ref in steps
        value = if ref isa ReferenceAssertion
            # Evaluate the type once, after the object, and check it before the next step.
            Expr(:(::), object, ref.type)
        elseif ref isa IndexReferer
            # Save raw splats; Julia expands them only after evaluating later indices.
            indices = lower_reference_indices!(setup, ref.refexpr, object, prefix)
            positional, keywords = split_keyword_indices(indices)
            expanded = gensym(prefix)
            indexvalue =
                length(positional) == 1 && !Meta.isexpr(positional[1], :(...)) ?
                Expr(:ref, expanded, 1) : expanded
            # Read with reference syntax over the resolved object and indices, so an
            # enclosing `@views` turns it into a view as in the original.
            result = Expr(
                :tuple,
                Expr(:ref, object, Expr(:(...), expanded), keywords...),
                index_info(indexvalue, keywords)
            )
            # Read the index in the caller's inbounds context, as the native read.
            closure = Expr(
                :function,
                Expr(:tuple, Expr(:(...), expanded)),
                inherit_inbounds(result)
            )
            packed = gensym(prefix)
            push!(setup, Expr(:(=), packed, Expr(:call, closure, positional...)))
            push!(refs, Expr(:ref, packed, 2))
            Expr(:ref, packed, 1)
        elseif ref isa FieldReferer
            push!(refs, referer_info(:field, ref.refname))
            Expr(:., object, ref.refname)
        else
            throw(
                ArgumentError(
                    "WithArgs does not support callee reference form $(typeof(ref))"
                )
            )
        end
        nextobject = gensym(prefix)
        push!(setup, Expr(:(=), nextobject, value))
        object = nextobject
    end
    Expr(:block, setup..., Expr(:tuple, object, Expr(tuple_refs ? :tuple : :vect, refs...)))
end

function wrap_call_frame(
    plan::CallPlan,
    body,
    prefix;
    timing = :early,
    entered = nothing,
    tuple_refs = false
)
    callee = plan.callee
    args = plan.operands
    if !isnothing(plan.callee_chain)
        # This is still the callee argument at the original caller scope. Resolve
        # the indexed read before the positional/keyword arguments, and retain its indices.
        callee = callee_frame(plan.callee_chain, prefix; tuple_refs)
    end
    if !isnothing(plan.rhs_chain)
        args = Any[args[1], callee_frame(plan.rhs_chain, prefix; tuple_refs)]
    end
    symbols = call_frame_symbols(prefix)
    ftype, atype, ktype = gensym(:F), gensym(:A), gensym(:K)
    # Pass resolved tuples through concrete type parameters. In particular, Julia
    # does not otherwise always specialize a forwarded Function/Vararg argument.
    typed_signature = Expr(
        :where,
        Expr(
            :tuple,
            Expr(:(::), symbols.callee, ftype),
            Expr(:(::), symbols.args, atype),
            Expr(:(::), symbols.kwargs, ktype)
        ),
        ftype,
        atype,
        ktype
    )
    if !isnothing(plan.literal)
        literal = Expr(:call, Expr(:curly, GlobalRef(Base, :Val), plan.literal))
        body = Expr(:block, Expr(:(=), literal_power_symbol(prefix), literal), body)
    end
    # Both frames inherit the caller's inbounds context, as the native call does.
    typed_frame = Expr(:function, typed_signature, inherit_inbounds(body))
    # With an entry flag, the keyword closure only collects the evaluated operands;
    # the caller sets the flag as a plain local and enters the typed frame, so the
    # flag is not captured in a heap Ref.
    collected = gensym(:collected)
    entry =
        isnothing(entered) ? nothing :
        Expr(
            :block,
            Expr(:(=), entered, true),
            Expr(
                :call,
                typed_frame,
                [Expr(:call, GlobalRef(Core, :getfield), collected, i) for i = 1:3]...
            )
        )
    signature = Expr(
        :tuple,
        Expr(:parameters, Expr(:(...), symbols.kwargs)),
        symbols.callee,
        Expr(:(...), symbols.args)
    )
    closure = Expr(
        :function,
        signature,
        inherit_inbounds(
            isnothing(entered) ?
            Expr(:call, typed_frame, symbols.callee, symbols.args, symbols.kwargs) :
            Expr(:tuple, symbols.callee, symbols.args, symbols.kwargs)
        )
    )
    # Native Julia lowering evaluates the original callee/arguments at the caller's
    # lexical scope, including keyword merging, splat iteration and type assertions.
    parameters = filter(a -> Meta.isexpr(a, :parameters), args)
    positional = filter(a -> !Meta.isexpr(a, :parameters), args)
    if timing == :late
        packed = gensym(:operands)
        # No getter closure may capture the user binding: evaluate operands in
        # their caller scope, then read the target, then enter the Advice frame.
        call = Expr(:call, closure, callee, Expr(:(...), packed))
        isnothing(entered) || (call = Expr(:block, Expr(:(=), collected, call), entry))
        # A parenthesized assignment operand `(w = 4)` would read as a named tuple
        # element; a block keeps it an assignment in the caller's scope.
        operands = [Meta.isexpr(a, :(=)) ? Expr(:block, a) : a for a in positional]
        return Expr(:block, Expr(:(=), packed, Expr(:tuple, operands...)), call)
    end
    call = Expr(:call, closure, parameters..., callee, positional...)
    isnothing(entered) ? call : Expr(:block, Expr(:(=), collected, call), entry)
end

struct Unknown <: Exception
    reason::String
end

unknown(message) = throw(Unknown(message))

# Only the empty keyword frame and the no-replacement form of proceed are in scope.
function captured_proceed(next, args::Tuple, kwargs)
    isempty(kwargs) || unknown("nonempty keyword frame")
    () -> next(args, kwargs)
end

const PROCEED = GlobalRef(AspectWeaver.Weaving, :RuntimeCallProceed)
const BUILTINS = Dict{Symbol, Any}(
    :push! => push!, :+ => (+), :- => (-), :(==) => (==),
    :count => count, :isequal => isequal, :throw => throw
)

struct Parameters
    required::Vector{Symbol}
    vararg::Union{Nothing, Symbol}
    kwargs::Union{Nothing, Symbol}
end

function splatname(ex)
    Meta.isexpr(ex, :..., 1) && only(ex.args) isa Symbol || unknown("unsupported splat")
    only(ex.args)
end

function parameters(sig)
    types = Symbol[]
    if Meta.isexpr(sig, :where)
        all(t -> t isa Symbol, sig.args[2:end]) || unknown("bounded type parameter")
        append!(types, sig.args[2:end])
        sig = first(sig.args)
    end
    parts = sig isa Symbol ? Any[sig] :
            Meta.isexpr(sig, :tuple) ? copy(sig.args) : unknown("function signature")
    kwargs = if !isempty(parts) && Meta.isexpr(first(parts), :parameters, 1)
        splatname(only(popfirst!(parts).args))
    end
    vararg = if !isempty(parts) && Meta.isexpr(last(parts), :...)
        splatname(pop!(parts))
    end
    required = Symbol[]
    used_types = Symbol[]
    for part in parts
        if Meta.isexpr(part, :(::), 2)
            name, typ = part.args
            typ isa Symbol && typ in types || unknown("type constraint")
            push!(used_types, typ)
        else
            name = part
        end
        name isa Symbol || unknown("parameter binding")
        push!(required, name)
    end
    # Independent, unconstrained type parameters match every argument.
    allunique(used_types) && Set(used_types) == Set(types) && allunique(types) ||
        unknown("shared or unused type parameter")
    names = filter(!isnothing, [required; vararg; kwargs])
    allunique(names) || unknown("duplicate parameter")
    Parameters(required, vararg, kwargs)
end

function compile_function(signature, body, bound)
    ps = parameters(signature)
    names = filter(!isnothing, [ps.required; ps.vararg; ps.kwargs])
    compiled = compile_expr(body, union(bound, names))
    return function (env, budget)
        function invoke(args...)
            budget[] -= 1
            budget[] >= 0 || unknown("interpreter fuel")
            n = length(ps.required)
            length(args) >= n && (!isnothing(ps.vararg) || length(args) == n) ||
                unknown("call arity")
            localenv = copy(env)
            for (i, name) in enumerate(ps.required)
                localenv[name] = args[i]
            end
            isnothing(ps.vararg) || (localenv[ps.vararg] = args[(n + 1):end])
            isnothing(ps.kwargs) || (localenv[ps.kwargs] = NamedTuple())
            compiled(localenv, budget)
        end
    end
end

function compile_call(ex, bound)
    callee = compile_expr(first(ex.args), bound)
    parts = ex.args[2:end]
    kw = if !isempty(parts) && Meta.isexpr(first(parts), :parameters, 1)
        ref = splatname(only(popfirst!(parts).args))
        compile_expr(ref, bound)
    end
    spread = map(x -> Meta.isexpr(x, :...), parts)
    compiled = map(parts, spread) do part, splat
        compile_expr(splat ? splatname(part) : part, bound)
    end
    return function (env, budget)
        f = callee(env, budget)
        args = Any[]
        for (term, splat) in zip(compiled, spread)
            value = term(env, budget)
            if splat
                value isa Tuple || unknown("non-tuple positional splat")
                append!(args, value)
            else
                push!(args, value)
            end
        end
        if !isnothing(kw)
            frame = kw(env, budget)
            frame isa NamedTuple && isempty(frame) || unknown("keyword splat")
        end
        f(args...)
    end
end

# Compile every subtree, including unused closures and untaken branches, before
# interpreting anything. Unknown syntax in dead code cannot turn into a pass.
function compile_expr(ex, bound)
    if ex isa Int || ex isa String
        return (env, budget) -> ex
    elseif ex isa Symbol
        ex in bound || unknown("unbound name $ex")
        return (env, budget) -> env[ex]
    elseif ex === PROCEED
        return (env, budget) -> captured_proceed
    elseif ex isa LineNumberNode
        return (env, budget) -> nothing
    elseif !(ex isa Expr)
        unknown("unsupported literal $(typeof(ex))")
    elseif ex.head in (:toplevel, :block)
        parts = map(x -> compile_expr(x, bound), ex.args)
        return function (env, budget)
            value = nothing
            for term in parts
                value = term(env, budget)
            end
            value
        end
    elseif ex.head === :meta
        ex.args == [:inline, :propagate_inbounds] ||
            (length(ex.args) == 2 && ex.args[1] === :aop && ex.args[2] isa String) ||
            unknown("metadata $(ex.args)")
        return (env, budget) -> nothing
    elseif ex.head in (:function, :->) && length(ex.args) == 2
        return compile_function(ex.args..., bound)
    elseif Meta.isexpr(ex, :(=), 2)
        lhs, body = ex.args
        # Late callee lookup captures the operands in a fresh tuple before the call.
        if lhs isa Symbol && Base.isgensym(lhs) && !(lhs in bound) && Meta.isexpr(body, :tuple)
            terms = map(x -> compile_expr(x, bound), body.args)
            push!(bound, lhs)
            return (env, budget) -> env[lhs] = Tuple(term(env, budget) for term in terms)
        end
        Meta.isexpr(lhs, :call) && first(lhs.args) === :target && !(:target in bound) ||
            unknown("unsupported assignment")
        push!(bound, :target)
        term = compile_function(Expr(:tuple, lhs.args[2:end]...), body, bound)
        return (env, budget) -> env[:target] = term(env, budget)
    elseif Meta.isexpr(ex, :if, 3)
        c, t, f = map(x -> compile_expr(x, copy(bound)), ex.args)
        return (env, budget) -> c(env, budget) ? t(env, budget) : f(env, budget)
    elseif Meta.isexpr(ex, :call) && !isempty(ex.args)
        return compile_call(ex, bound)
    end
    unknown("unsupported AST head $(ex.head)")
end

function observation(tag, value, events)
    (; tag, value, events, evaluations = count(e -> e in ("operand", "operand2"), events))
end

function same_observation(actual, expected)
    actual.tag === expected.tag && actual.value === expected.value &&
        Tuple(actual.events) === Tuple(expected.events) && actual.evaluations === expected.evaluations
end

function interpret(ex; fuel = 400)
    events = String[]
    env = merge(copy(BUILTINS), Dict(:events => events))
    try
        compiled = compile_expr(ex, Set(keys(env)))
        observation(:val, compiled(env, Ref(fuel)), events)
    catch err
        err isa String && return observation(:exn, err, events)
        err isa Unknown && return err
        err isa MethodError && return Unknown("unsupported call: $(err.f)")
        rethrow()
    end
end

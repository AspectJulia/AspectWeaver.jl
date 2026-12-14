function is_empty_referer(referers)
    count(r -> !(r isa Unresolved), referers) == 0
end


function parse_ref(e)

    head = e |> ex_head
    args = e |> ex_args
    if head == :ref || is_dot_field(e)
        parse_ref_chain(e)
    elseif head == :(::)
        parse_ref(args[1])
    elseif head == :tuple
        parse_tuple_ref(e, TupleReferer[])
    elseif head == :curly || e isa Symbol
        [(e, [])]
    elseif !isnothing(e)
        # Includes a dotted function value `(.+)`, a computed `Base.BroadcastFunction`.
        computed_base(e)
    else
        @info "Not supported node, $e"
    end

end


# The path is outermost first while descending. Each leaf copies it once in the
# opposite order; parent tuples only flatten pairs and preserve their vector types.
function parse_tuple_ref(e, path)
    head, args = ex_parse(e)
    head == :(::) && return parse_tuple_ref(args[1], path)
    if head == :tuple
        isempty(args) && return []
        groups = Vector{Any}(undef, length(args))
        for (i, arg) in enumerate(args)
            push!(path, TupleReferer(i))
            parts = parse_tuple_ref(arg, path)
            pop!(path)
            # Mapping at this level narrows nonempty children again, even when
            # an empty sibling made that child's flattened vector abstract.
            groups[i] = narrowed_map(identity, parts)
        end
        items = Any[]
        for group in groups, item in group
            push!(items, item)
        end
        E = eltype(narrowed_eltype(groups))
        return E === Any ? items : collect_as(E, items)
    end
    narrowed_map(parse_ref(e)) do @nospecialize(pair)
        name, refs = pair
        (name, spliced(refs, Iterators.reverse(path)))
    end
end

"""Whether `e` is an index or a field step of a reference chain."""
chain_step(e) = ex_head(e) == :ref || is_dot_field(e)

"""A type assertion at its written position in an executable reference chain."""
struct ReferenceAssertion
    type::Any
end

"""The base and executable steps, including assertions omitted by Pointcut matching."""
function reference_steps(ex)
    steps = Any[]
    while true
        if chain_step(ex)
            push!(steps, step_referer(ex))
        elseif ex_isexpr(ex, :(::), 2)
            push!(steps, ReferenceAssertion(ex.args[2]))
        else
            break
        end
        ex = ex.args[1]
    end
    (ex, reverse!(steps))
end

"""Executable target steps, retaining the computed-base marker used by assignment lowering."""
function reference_target(ex)
    base, steps = reference_steps(ex)
    name, refs = only(parse_value_ref(base))
    (name, [refs; steps])
end

"""The referer of chain step `e`."""
function step_referer(e)
    args = ex_args(e)
    ex_head(e) == :ref ? IndexReferer(args[2:end]) : FieldReferer(args[2])
end

"""Fill `referers[stop-depth+1:stop]` with the referers of the `depth` steps of chain `e`,
outermost last; type assertions in the chain are skipped."""
function fill_steps!(referers, e, stop, depth)
    i = stop
    while i > stop - depth
        if chain_step(e)
            referers[i] = step_referer(e)
            i -= 1
        end
        e = ex_args(e)[1]
    end
    referers
end

"""`parse_ref` of an index or field chain. Each target's referers are built once from
the referers of the chain's base and the chain's steps, instead of being copied at every
step; a deep chain would otherwise copy quadratically many referers."""
function parse_ref_chain(e)
    depth = 0
    object = e
    while true
        if chain_step(object)
            depth += 1
        elseif ex_head(object) != :(::) || value_tuple(object)
            # A typed tuple object, `((a, b)::T)[1]`, keeps its assertion in its value.
            break
        end
        object = ex_args(object)[1]
    end
    parts = parse_value_ref(object)
    if !(parts isa Vector) || isempty(parts)
        # Step by step, so `map` decides the type of an empty result as before.
        steps = fill_steps!(Vector{Any}(undef, depth), e, depth, depth)
        for step in steps
            parts = narrowed_map(parts) do @nospecialize(pair)
                name, refs = pair
                (name, spliced(refs, (step,)))
            end
        end
        return parts
    end
    narrowed_map(parts) do @nospecialize(pair)
        name, refs = pair
        referers = Vector{Any}(undef, length(refs) + depth)
        for i in eachindex(refs)
            referers[i] = refs[i]
        end
        fill_steps!(referers, e, length(referers), depth)
        (name, promoted_vector(referers))
    end
end

"""A base without a name, such as `f()` in `f().x`, read as one value."""
computed_base(e) = [(nothing, [Unresolved(e)])]

"""Whether `e` is a tuple, possibly under type assertions."""
function value_tuple(@nospecialize(e))
    while ex_head(e) == :(::) && !isempty(ex_args(e))
        e = ex_args(e)[1]
    end
    ex_head(e) == :tuple
end

"""`parse_ref` of an expression read as one value: the object of an index or field, or
a callee. A tuple destructures only as an assignment target; read as a value,
`(a, b)[1]` or `(a, b)(x)`, it is one computed value without names."""
parse_value_ref(e) = value_tuple(e) ? computed_base(e) : parse_ref(e)

"""Whether a nameless target reads a field or index of a computed base (`f().x`)."""
computed_reference(name, referers) =
    isnothing(name) &&
    length(referers) > 1 &&
    first(referers) isa Unresolved &&
    !any(r -> r isa TupleReferer, referers)


function referers_to_str(referers, init = "%")
    length(referers) > 8 || return short_referers_to_str(referers, init)
    io = IOBuffer()
    prefixes = String[]
    print(io, init)
    for r in referers
        if r isa IndexReferer
            print(io, "[]")
        elseif r isa FieldReferer
            print(io, '.', r.refname.value)
        elseif r isa TupleReferer
            push!(prefixes, "(" * repeat(",", r.nth - 1))
            print(io, r.nth == 1 ? "," : "", ')')
        elseif r isa PropertyReferer
            push!(prefixes, "(;")
            print(io, ')')
        elseif r isa RestReferer
            push!(prefixes, "(" * repeat(",", r.nth - 1) * "...")
            print(io, r.nth == 1 ? "," : "", ')')
        elseif r isa Unresolved
            @info "Unresolved referer found"
            return nothing
        end
    end
    isempty(prefixes) && return String(take!(io))
    # Wrappers open outside earlier wrappers; their closings and field suffixes
    # stay in visit order. Never copy the already rendered inner expression.
    result = IOBuffer()
    for prefix in Iterators.reverse(prefixes)
        print(result, prefix)
    end
    write(result, take!(io))
    String(take!(result))
end

# Concatenating per step copies the string so far, quadratic in a long chain; for a
# few steps it allocates less than a buffer.
function short_referers_to_str(referers, init)
    for r in referers
        if r isa IndexReferer
            init = "$init[]"
        elseif r isa FieldReferer
            init = "$init.$(r.refname.value)"
        elseif r isa TupleReferer
            init = "($(repeat(",", r.nth-1))$init$(r.nth == 1 ? "," : "" ))"
        elseif r isa PropertyReferer
            # The property has the target's name, `(; a)`.
            init = "(;$init)"
        elseif r isa RestReferer
            # `...` before the target, so the text has `%.` only for a field target.
            init = "($(repeat(",", r.nth-1))...$init$(r.nth == 1 ? "," : ""))"
        elseif r isa Unresolved
            @info "Unresolved referer found"
            return nothing
        end
    end
    init
end

"""`resolved`, a `preresolve` result, with the temporaries that its `pre` statements
assign declared `local`. In a top-level block an undeclared temporary is a module
global, so reentrant evaluations would share it and it would keep its value alive."""
function declare_temporaries(resolved)
    init, pre, base, info = resolved
    temporaries = Any[s.args[1] for s in pre if Meta.isexpr(s, :(=))]
    isempty(temporaries) || push!(init, Expr(:local, temporaries...))
    (init, pre, base, info)
end

function generate_reference_precall(referers, name, sym_prefix::Symbol)
    if isnothing(name) && !isempty(referers) && first(referers) isa Unresolved
        # A computed base is the chain's first object, evaluated once.
        name = first(referers).refexpr
        referers = referers[2:end]
    end
    st_base = name
    st_pre_call = []
    st_info = []
    if !isempty(referers)
        object = gensym(sym_prefix)
        push!(st_pre_call, Expr(:(=), object, st_base))
        st_base = object
    end
    for (index, ref) in enumerate(referers)
        if ref isa ReferenceAssertion
            st_base = Expr(:(::), st_base, ref.type)
        elseif ref isa IndexReferer
            indices =
                lower_reference_indices!(st_pre_call, ref.refexpr, st_base, sym_prefix)
            positional, keywords = split_keyword_indices(indices)
            # Native indexing evaluates all index expressions before expanding splats.
            # Materialize that expansion once for both the target and its metadata.
            if any(i -> Meta.isexpr(i, :(...)), positional)
                expanded = gensym(sym_prefix)
                push!(st_pre_call, Expr(:(=), expanded, Expr(:tuple, positional...)))
                indices = [Expr(:(...), expanded); keywords]
                value = expanded
            else
                value =
                    length(positional) == 1 ? positional[1] : Expr(:tuple, positional...)
            end
            push!(st_info, index_info(value, keywords))
            st_base = Expr(:ref, st_base, indices...)
        elseif ref isa FieldReferer
            push!(st_info, referer_info(:field, ref.refname))
            st_base = Expr(:., st_base, ref.refname)
        else
            throw(ArgumentError("WithArgs does not support reference form $(typeof(ref))"))
        end
        if index < length(referers)
            object = gensym(sym_prefix)
            push!(st_pre_call, Expr(:(=), object, st_base))
            st_base = object
        end
    end
    (st_pre_call, st_base, Expr(:vect, st_info...))
end

"""Whether a symbol in `names` occurs anywhere in `x`, as Julia's lowering searches
indices for `end`."""
contains_symbol(@nospecialize(x), names) =
    x isa Symbol ? x in names :
    x isa Expr ? any(a -> contains_symbol(a, names), x.args) :
    x isa AbstractVector && any(a -> contains_symbol(a, names), x)

"""Reference information of one index or field step of a target."""
referer_info(kind, value) =
    Expr(:tuple, Expr(:(=), :type, QuoteNode(kind)), Expr(:(=), :value, value))

"""Reference information of an index step. Keyword indices, if any, are reported by
name as the named tuple `kargs`."""
function index_info(value, keywords)
    info = referer_info(:index, value)
    isempty(keywords) ||
        push!(info.args, Expr(:(=), :kargs, Expr(:tuple, Expr(:parameters, keywords...))))
    info
end

"""The positional (possibly splatted) and the keyword indices of `indices`."""
split_keyword_indices(indices) =
    (filter(i -> !Meta.isexpr(i, :kw), indices), filter(i -> Meta.isexpr(i, :kw), indices))

"""Save each index of `exprs` in its own temporary, resolving `begin`/`end` against
`object` and the current dimension. Splatted indices are returned unexpanded. A keyword
index `k = v` saves only `v` and keeps its name; as in Julia's lowering, it still counts
as a dimension for later `begin`/`end`."""
function lower_indices!(statements, exprs, object, prefix)
    indices = Any[]
    splats = Any[]
    for (position, ex) in enumerate(exprs)
        splat = Meta.isexpr(ex, :(...))
        keyword = Meta.isexpr(ex, :kw)
        raw = index_value(ex)
        # Only a bound needs the lengths of preceding splats. Defer that AST
        # until lowering reaches the bound, without scanning the index twice.
        dimension = isempty(splats) ? position : () -> index_dimension(position, splats)
        index = gensym(prefix)
        resolved =
            raw == :(:) ? Expr(:call, GlobalRef(Base, :Colon)) :
            lower_index_bounds(raw, object, dimension, length(exprs) > 1)
        push!(statements, Expr(:(=), index, resolved))
        push!(
            indices,
            splat ? Expr(:(...), index) : keyword ? Expr(:kw, ex.args[1], index) : index
        )
        splat && push!(splats, index)
    end
    indices
end

"""The dimension of the index at `position`, after the saved `splats` that precede it.
As Julia's lowering, this adds the splats' lengths in one call, the last splat first."""
index_dimension(position, splats) =
    isempty(splats) ? position :
    Expr(
        :call,
        GlobalRef(Base, :+),
        position - length(splats),
        (Expr(:call, GlobalRef(Base, :length), s) for s in Iterators.reverse(splats))...
    )

"""`lower_indices!` for a reference whose object `statements` evaluate. Without
`begin`/`end`, Julia evaluates splatted indices before the object and before the
earlier steps of the chain."""
function lower_reference_indices!(statements, exprs, object, prefix)
    splat_first =
        any(e -> Meta.isexpr(e, :(...)), exprs) && !contains_symbol(exprs, (:begin, :end))
    splat_first || return lower_indices!(statements, exprs, object, prefix)
    lowered = Any[]
    indices = lower_indices!(lowered, exprs, object, prefix)
    prepend!(statements, lowered)
    indices
end

"""The expression an index evaluates: the value of a keyword or splatted index."""
index_value(ex) = Meta.isexpr(ex, (:(...), :kw)) ? ex_args(ex)[end] : ex

"""Whether `lower_index_bounds` resolves a symbol of `names` in `ex` against its object."""
function resolves_bound(@nospecialize(ex), names, depth::Int = 0)
    ex isa Symbol && return depth == 0 && ex in names
    ex isa Expr || return false
    ex.head === :inert && return false
    inner = ex.head === :quote ? depth + 1 : ex.head === :$ && depth > 0 ? depth - 1 : depth
    depth == 0 && ex.head === :ref && return resolves_bound(ex.args[1], names)
    depth == 0 && ex.head === :kw && return resolves_bound(ex.args[2], names)
    any(a -> resolves_bound(a, names, inner), ex.args)
end

function lower_index_bounds(ex, object, dimension, multidimensional, depth::Int = 0)
    if ex isa Expr && ex.head === :inert
        return ex
    elseif ex isa Expr && (depth > 0 || ex.head === :quote)
        inner = ex.head === :quote ? depth + 1 : ex.head === :$ ? depth - 1 : depth
        return Expr(
            ex.head,
            [
                lower_index_bounds(arg, object, dimension, multidimensional, inner) for
                arg in ex.args
            ]...
        )
    elseif depth > 0
        return ex
    elseif ex == :end || ex == :begin
        axis = dimension isa Function ? dimension() : dimension
        if ex == :begin && !(axis isa Int)
            # After a splat, Julia reads `begin` from the computed dimension's axes.
            return Expr(
                :call,
                GlobalRef(Base, :first),
                Expr(:call, GlobalRef(Base, :axes), object, axis)
            )
        end
        operation = ex == :end ? :lastindex : :firstindex
        return Expr(
            :call,
            GlobalRef(Base, operation),
            object,
            (multidimensional ? [axis] : [])...
        )
    elseif Meta.isexpr(ex, :ref)
        # As in Julia's lowering, a nested reference's base still belongs to this
        # object's scope; only its own indices bind to the nested object.
        return Expr(
            :ref,
            lower_index_bounds(ex.args[1], object, dimension, multidimensional),
            ex.args[2:end]...
        )
    elseif Meta.isexpr(ex, :kw)
        # A keyword name is not a value, so Julia keeps `f(; var"end" = 1)` as is.
        return Expr(
            :kw,
            ex.args[1],
            lower_index_bounds(ex.args[2], object, dimension, multidimensional)
        )
    elseif ex isa Expr && !(ex.head in (:quote, :inert))
        return Expr(
            ex.head,
            [
                lower_index_bounds(arg, object, dimension, multidimensional) for
                arg in ex.args
            ]...
        )
    end
    ex
end

function to_nativereferers(referers)
    map(referer -> if referer isa IndexReferer
        IndexReferer(native_copies(referer.refexpr))
    elseif referer isa Unresolved
        Unresolved(to_nativeexpr(referer.refexpr))
    else
        referer
    end, referers)
end

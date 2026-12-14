"""Recognize surface dotted syntax without lowering or evaluating user expressions. A name
such as `var".foo"` starts with a dot but is an ordinary function, as Julia sees it."""
function is_dotted_operator(name)
    name isa Symbol || return false
    text = string(name)
    startswith(text, ".") &&
        length(text) > 1 &&
        !startswith(text, "..") &&
        Base.isoperator(name)
end

"""The kind of dotted syntax `ex` is, read from its unchanged AST, with the operator of
a dotted function value:

- `:field`: `obj.field`, a field step of a reference.
- `:broadcast_call`: `f.(xs...)`.
- `:function_value`: `(.+)`, Julia's `Base.BroadcastFunction(+)`.
- `:operator_call`: `(.+)(a, b)`, a call of a function value that Julia lowers, as
  `a .+ b`, to one fused broadcast of `+`.
- `:other`: another `:.` node, such as an unparsed `Expr(:., a, :b)`.

`operator` is the undotted operator of a function value or its call, else `nothing`.
`nothing` is returned for syntax that is not dotted."""
function classify_dot_syntax(@nospecialize(ex))
    ex isa Expr || return nothing
    head, args = ex_parse(ex)
    if head === :(.)
        if length(args) == 2
            args[2] isa QuoteNode && return (; kind = :field, operator = nothing)
            ex_isexpr(args[2], :tuple) &&
                return (; kind = :broadcast_call, operator = nothing)
        elseif length(args) == 1 && args[1] isa Symbol
            return (; kind = :function_value, operator = args[1])
        end
        return (; kind = :other, operator = nothing)
    elseif head === :call && !isempty(args)
        operator = dot_function_operator(args[1])
        isnothing(operator) || return (; kind = :operator_call, operator)
    end
    nothing
end

"""The undotted operator of a dotted function value `(.op)`, or `nothing`."""
function dot_function_operator(@nospecialize(ex))
    ex isa Expr && ex_head(ex) === :(.) || return nothing
    args = ex_args(ex)
    length(args) == 1 && args[1] isa Symbol ? args[1] : nothing
end

"""Whether `ex` is a field step `obj.field`."""
is_dot_field(@nospecialize(ex)) =
    ex_head(ex) === :(.) && (args = ex_args(ex); length(args) == 2 && args[2] isa QuoteNode)

const DOTTED_SHORT_CIRCUIT_HEADS = (Symbol(".&&"), Symbol(".||"))

"""Whether `head` and `args` have the shape of a chained comparison, operands at the odd
positions and operators between them."""
is_comparison_chain(head, args) =
    head === :comparison && length(args) >= 3 && isodd(length(args))

"""Whether a chained comparison broadcasts: Julia lowers it with `.&` once any link is
dotted."""
is_dotted_comparison(head, args) =
    is_comparison_chain(head, args) &&
    any(i -> is_dotted_operator(args[i]), 2:2:length(args))

"""Whether `x && y`, `x || y` or a chained comparison without a dotted link is one whole
expression, the syntax `PC(:short_circuit)` and `PC(:chained_comparison)` select. Its
dotted forms are broadcast calls instead (`is_dotted_operation`)."""
is_undotted_operation(head, args) =
    head in SHORT_CIRCUIT_HEADS && length(args) == 2 ||
    is_comparison_chain(head, args) && !is_dotted_comparison(head, args)

"""Whether `x .&& y`, `x .|| y` or a dotted comparison is one whole broadcast call."""
is_dotted_operation(head, args) =
    head in DOTTED_SHORT_CIRCUIT_HEADS || is_dotted_comparison(head, args)

"""The call name of a dotted operation: `&&`, `||`, or the undotted operator shared by
every comparison link (`nothing` when the links differ)."""
function dotted_operation_name(head, args)
    head === :comparison || return Symbol(string(head)[2:end])
    name = nothing
    for i = 2:2:length(args)
        op = args[i]
        op isa Symbol || return nothing
        is_dotted_operator(op) && (op = Symbol(string(op)[2:end]))
        isnothing(name) ? (name = op) : name === op || return nothing
    end
    name
end

"""Argument positions of the operands of a broadcast call, or of an undotted
short-circuit expression or chained comparison."""
broadcast_operand_indices(head, args) =
    head === :comparison ? (1:2:length(args)) :
    head in DOTTED_SHORT_CIRCUIT_HEADS || head in SHORT_CIRCUIT_HEADS ? (1:length(args)) :
    (2:length(args))

function broadcast_kind(ex)
    ex isa Expr || return nothing
    head, args = ex_parse(ex)
    head === :do &&
        length(args) >= 2 &&
        ex_isexpr(args[1], :call) &&
        return broadcast_kind(args[1])
    dot = classify_dot_syntax(ex)
    if !isnothing(dot) && dot.kind in (:broadcast_call, :operator_call)
        return :call
    elseif head == :call && !isempty(args) && is_dotted_operator(args[1])
        return :call
    elseif is_dotted_operation(head, args)
        return :call
    elseif head == Symbol(".=")
        return :assignment
    elseif head in DOTTED_UPDATE_ASSIGNMENT_HEADS
        return :update
    end
    nothing
end

function is_raw_dot_macro(ex)
    ex_isexpr(ex, :macrocall) || return false
    name = first(ex_args(ex))
    any(sym -> is_base_macro(name, sym, (Base, Base.Broadcast)), DOT_MACRO_NAMES)
end

const DOT_MACRO_NAMES = (Symbol("@__dot__"), Symbol("@."))

"""Whether `ex` is Base's `@.` with one argument. An unqualified name is taken as Base's,
as an unqualified `@generated` is."""
function is_base_dot_macro(ex)
    is_raw_dot_macro(ex) && length(ex_args(ex)) == 3
end

"""Positions inside unexpanded `@.` arguments, kept as the argument roots only.

A position is inside when a root is its prefix and each later index is an executable
child, the positions `broadcast_selection_guards` would visit. A test walks the
position's own path, so the size of the `@.` arguments costs nothing until queried.
`roots` marks a root by holding its subtree in `selected`.
"""
struct RawDotArguments <: AbstractSet{Tuple}
    roots::PositionTrie
end

RawDotArguments() = RawDotArguments(PositionTrie())

function Base.in(@nospecialize(position), s::RawDotArguments)
    isempty(s.roots.children) && return false
    key = position_key(position)
    isnothing(key) && return false
    t = key.position
    node = s.roots
    ex = nothing
    inside = false
    for d = 1:length(t)
        i = getfield(t, d)
        i isa Int || return false
        if inside
            ex isa Expr || return false
            args = ex_args(ex)
            i in executable_child_indices(ex, args) || return false
            ex = args[i]
        else
            node = trie_child(node, i)
            isnothing(node) && return false
            if !isnothing(node.selected)
                inside = true
                ex = node.selected[]
            end
        end
    end
    inside
end

"""Every position inside the arguments, in no particular order."""
function raw_dot_positions(s::RawDotArguments)
    positions = Tuple[]
    stack = Int[]
    function visit_inside(ex)
        push!(positions, Tuple(stack))
        ex isa Expr || return
        args = ex_args(ex)
        for i in executable_child_indices(ex, args)
            push!(stack, i)
            visit_inside(args[i])
            pop!(stack)
        end
    end
    function visit_roots(node::PositionTrie)
        isnothing(node.selected) || return visit_inside(node.selected[])
        for (i, child) in node.children
            push!(stack, i)
            visit_roots(child)
            pop!(stack)
        end
    end
    visit_roots(s.roots)
    positions
end

Base.length(s::RawDotArguments) = length(raw_dot_positions(s))
Base.isempty(s::RawDotArguments) = isempty(s.roots.children)
Base.iterate(s::RawDotArguments) = iterate(s, (raw_dot_positions(s), 1))
function Base.iterate(::RawDotArguments, (positions, i))
    i > length(positions) ? nothing : (positions[i], (positions, i + 1))
end

"""The value of `broadcast_selection_guards`."""
const BroadcastGuards = @NamedTuple{fused::PositionSet, raw_dot_arguments::RawDotArguments}

"""Positions whose insertion would break fusion or alter an unexpanded @. argument.

The `@.` arguments are not visited: `raw_dot_arguments` keeps only their roots, and a
fused position inside one is rejected as a `@.` argument first, so `fused` omits it.
"""
function broadcast_selection_guards(st)
    fused = PositionSet()
    raw_dot_arguments = RawDotArguments()
    # The current position is a stack of argument indices; a tuple is built only for
    # recorded positions, and the visitor is compiled once, not once per depth.
    stack = Int[]
    record!(set, extra...) = push!(set, Tuple(Int[stack; extra...]))
    function visit(ex)
        head, args = ex_parse(ex)
        kind = broadcast_kind(ex)
        if kind == :call && head == :.
            # This tuple is the call's argument container; a tuple-valued argument,
            # keyword value or splat nested inside it is a materialization boundary.
            for (i, arg) in enumerate(ex_args(args[2]))
                broadcast_kind(arg) == :call && record!(fused, 2, i)
            end
        elseif kind == :call
            for i in broadcast_operand_indices(head, args)
                broadcast_kind(args[i]) == :call && record!(fused, i)
            end
        elseif kind in (:assignment, :update) && length(args) == 2
            broadcast_kind(args[2]) == :call && record!(fused, 2)
        end
        raw_dot = is_raw_dot_macro(ex)
        node = raw_dot ? trie_path!(raw_dot_arguments.roots, stack) : nothing
        for i in executable_child_indices(ex, args)
            if raw_dot
                # Each executable argument of `@.` is a root (`i >= 3` for a macrocall).
                get!(PositionTrie, node.children, i).selected = Ref{Any}(args[i])
            elseif args[i] isa Expr
                # Leaves outside `@.` record nothing; visiting them compiled per type.
                push!(stack, i)
                visit(args[i])
                pop!(stack)
            end
        end
    end
    st isa Expr && visit(st)
    BroadcastGuards((fused, raw_dot_arguments))
end

"""Trie node at the position held by `stack`, created as needed."""
function trie_path!(trie::PositionTrie, stack::Vector{Int})
    node = trie
    for i in stack
        node = get!(PositionTrie, node.children, i)
    end
    node
end

function get_function_head(e)
    (head, args) = e |> ex_parse
    if head in (:(::), :where)
        get_function_head(args[1])
    elseif head == :call
        (args[1], args[2:end])
    else
        nothing
    end
end

function has_function_head(e)
    head, args = ex_parse(e)
    if head in (:(::), :where)
        has_function_head(args[1])
    elseif head == :call
        # Preserve malformed-call bounds errors without copying the parameters.
        checkbounds(args, 1)
        true
    else
        false
    end
end

"""The defaults of the signature of named definition `def` (`function f(...) ... end` or
`f(...) = ...`): each with the child positions from `def` to its right-hand side
(`default_value_path`), its `ArgumentSpec`, whether it is a keyword one, and its place
among the positional, or keyword, declarations. They are sorted by position, so keyword
defaults come first."""
function default_argument_sites(def)
    sites = Tuple{Tuple, ArgumentSpec, Bool, Int}[]
    signature = ex_args(def)[1]
    path = (1,)
    while ex_head(signature) in (:(::), :where)
        signature = ex_args(signature)[1]
        path = (path..., 1)
    end
    ex_isexpr(signature, :call) || return sites
    args = ex_args(signature)
    function add!(declaration, at, keyword, position)
        spec = parse_argument(declaration, keyword ? :kw : :normal)
        rhs = default_value_path(spec)
        isnothing(rhs) || push!(sites, ((at..., rhs...), spec, keyword, position))
    end
    keywords = length(args) >= 2 && ex_isexpr(args[2], :parameters) ? 2 : 0
    for (position, i) in enumerate((keywords==0 ? 2 : 3):length(args))
        add!(args[i], (path..., i), false, position)
    end
    if keywords != 0
        for (position, declaration) in enumerate(ex_args(args[2]))
            add!(declaration, (path..., 2, position), true, position)
        end
    end
    # Keyword declarations come first in the AST, which the index visits in order.
    sort!(sites; by = first)
end

"""The name bound to the object of a callable definition `function (name::T)(...)`."""
function callable_receiver(name)
    ex_isexpr(name, :(::)) && length(ex_args(name)) == 2 || return nothing
    receiver = ex_args(name)[1]
    receiver isa Symbol && !all(==('_'), String(receiver)) ? receiver : nothing
end

"""Argument declarations used to index and advise anonymous-function/do-block execution."""
function lambda_arguments(signature)
    if ex_isexpr(signature, :where) # type variables wrap the entire arrow signature
        lambda_arguments(ex_args(signature)[1])
    elseif ex_isexpr(signature, :tuple)
        [ex_args(signature)...]
    elseif ex_isexpr(signature, :block) # (a; b=1) -> ...: positional first, keywords after `;`
        declared = filter(a -> !(a isa LineNumberNode), ex_args(signature))
        isempty(declared) ? [] : [declared[1], Expr(:parameters, declared[2:end]...)]
    else
        [signature]
    end
end

"""Parameters of `function (args...)[::T] [where ...]`, or nothing for named signatures."""
function anonymous_signature(signature)
    while ex_head(signature) in (:(::), :where) && length(ex_args(signature)) >= 2
        signature = ex_args(signature)[1]
    end
    ex_head(signature) in (:tuple, :block, :(...)) ? signature : nothing
end

const UPDATE_ASSIGNMENT_HEADS = Symbol.([
    "+=",
    "-=",
    "*=",
    "/=",
    "//=",
    "\\=",
    "^=",
    "÷=",
    "%=",
    "|=",
    "&=",
    "⊻=",
    "<<=",
    ">>=",
    ">>>="
])
const DOTTED_UPDATE_ASSIGNMENT_HEADS = Symbol.("." .* string.(UPDATE_ASSIGNMENT_HEADS))

function definition_name(ex)
    ex isa Symbol && return ex
    ex_head(ex) in (:curly, :(<:)) && return definition_name(ex_args(ex)[1])
    throw(ArgumentError("Unsupported struct name: $ex"))
end

"""The ranges of a generator's arguments and its filter condition, or `nothing` without
a filter; the parser puts every range of `... for i = a, j = b if c` inside `:filter`."""
function generator_iteration(args)
    length(args) == 2 && ex_head(args[2]) === :filter || return (args[2:end], nothing)
    filter = ex_args(args[2])
    (filter[2:end], filter[1])
end

"""A read of a named or computed base; `_` and a `T{...}` base are not references."""
reference_node(e, name, referers, meta) =
    name isa Symbol && name != :_ || computed_reference(name, referers) ?
    ReferenceNode(e, name, referers, meta) : IGNORED

"""The reference occurrences of index read `e`."""
index_references(e, meta) = narrowed_map(parse_ref(e)) do @nospecialize(pair)
    name, referers = pair
    # T{...}[...] is ambiguous between indexing and typed array construction;
    # preserve its native AST and let structure_index visit its children instead.
    reference_node(e, name, referers, meta)
end

"""Whether `e` reads without an index, `r[]`."""
zero_index_read(@nospecialize(e)) = ex_isexpr(e, :ref) && length(ex_args(e)) == 1

"""The reference occurrences of a read without an index, `r[]`, as `extract` gives for
an indexed read, with an empty index. `extract` gives none, so other selections do not
change; `structure_index` calls this instead for a selection that asks for these reads.
Julia parses a typed empty array `T[]` the same way and lowers both to `getindex(T)`,
so `T[]` is a read of `T`; a `T{...}[]` base is not a reference, as for `T{...}[i]`."""
zero_index_reference(e) = index_references(e, ex_meta(e))

"""Whether assignment target `e`, a tuple possibly under type assertions, destructures
a property, `(; a, b)`, or slurps, `(a, rest...)`, at any depth."""
function extended_destructuring(@nospecialize(e))
    value_tuple(e) || return false
    while ex_head(e) == :(::)
        e = ex_args(e)[1]
    end
    any(ex_args(e)) do @nospecialize(arg)
        ex_head(arg) in (:parameters, :(...)) || extended_destructuring(arg)
    end
end

"""The variable of property target `p` in `(; p) = value`, possibly typed `name::T`, or
`nothing` for a form that Julia rejects."""
function property_target(@nospecialize(p))
    p isa Symbol && return p
    ex_head(p) == :(::) &&
        length(ex_args(p)) == 2 &&
        ex_args(p)[1] isa Symbol &&
        return ex_args(p)[1]
    nothing
end

"""The name, referers and written type annotation of each target of `=`.
A tuple target also destructures properties,
`(; a, b)`, each one a `PropertyReferer`, and slurps, `(a, rest...)`, whose target has a
`RestReferer` for its tuple position. Other targets are read as `parse_ref` reads them."""
function parse_target(@nospecialize(e))
    extended_destructuring(e) || return [
        (name, refs, assignment_annotation(e, refs)) for (name, refs) in parse_ref(e)
    ]
    while ex_head(e) == :(::)
        e = ex_args(e)[1]
    end
    items = Tuple{Any, Vector{Referer}, Any}[]
    for (i, arg) in enumerate(ex_args(e))
        if ex_head(arg) == :parameters
            for p in ex_args(arg)
                name = property_target(p)
                isnothing(name) || push!(
                    items,
                    (
                        name,
                        Referer[PropertyReferer(name)],
                        assignment_annotation(p, Referer[])
                    )
                )
            end
            continue
        end
        slurp = ex_head(arg) == :(...)
        step = slurp ? RestReferer(i) : TupleReferer(i)
        for (name, refs, annotation) in parse_target(slurp ? ex_args(arg)[1] : arg)
            push!(items, (name, Referer[refs; step], annotation))
        end
    end
    items
end

"""Whether `e` is a whole undotted short-circuit expression or chained comparison."""
operation_syntax(@nospecialize(e)) =
    e isa Expr && is_undotted_operation(ex_head(e), ex_args(e))

"""The occurrence of operation `e` (`operation_syntax`). `extract` gives none, so other
selections do not change; `structure_index` calls this instead for a selection that asks
for these expressions, as it calls `zero_index_reference`."""
operation_occurrence(e) =
    OperationNode(e, ex_head(e) === :comparison ? nothing : ex_head(e), ex_meta(e))

"""Pipes whose right-hand side is also a logical call of the left-hand side; for `.|>`
that call is a broadcast."""
const PIPE_OPERATORS = (:(|>), Symbol(".|>"))

"""The operator symbol of a call's callee, `.op` for a dotted function value `(.op)`
classified as `dot`; `callee` itself otherwise."""
call_operator(dot, @nospecialize(callee)) =
    !isnothing(dot) && dot.kind == :operator_call ? Symbol(".", dot.operator) : callee

"""What the do block applies its callback to, given the do block's first argument:
`:call` for an ordinary call, `:macrocall` for a macro call, to which Julia passes the
callback as the macro's first argument, and `:other` for any other syntax."""
function do_target(@nospecialize(callee))
    ex_isexpr(callee, :call) && return :call
    ex_isexpr(callee, :macrocall) && return :macrocall
    :other
end

function selection_call_parts(@nospecialize(ex))
    args = ex_args(ex)
    call = ex
    if ex_head(ex) === :do
        call = args[1]
        callee = ex_args(call)
        args = [callee[1], args[2], callee[2:end]...]
    end
    (; args, dot = classify_dot_syntax(call))
end

function call_nodes(@nospecialize(ex), meta)
    args, dot = selection_call_parts(ex)
    # `(.+)(a, b)` is a call of the undotted operator, including a do callback.
    result =
        !isnothing(dot) && dot.kind === :operator_call ?
        [FunctionCallNode(ex, dot.operator, [], args[2:end], true, meta)] :
        narrowed_map(parse_value_ref(args[1])) do @nospecialize(pair)
            name, referers = pair
            dotted = is_dotted_operator(name)
            selected_name = dotted ? Symbol(string(name)[2:end]) : name
            FunctionCallNode(ex, selected_name, referers, args[2:end], dotted, meta)
        end
    pipe = call_operator(dot, args[1])
    if pipe in PIPE_OPERATORS
        dotted_pipe = pipe != :(|>)
        result2 = narrowed_map(parse_value_ref(args[3])) do @nospecialize(pair)
            name, referers = pair
            FunctionCallNode(ex, name, referers, [args[2]], dotted_pipe, meta)
        end
        result = spliced(result, result2)
    end
    result
end

function extract(
    e,
    parent_e = nothing,
    argindex = 1;
    do_callback = false
)::Union{Nothing, ExprType, Array}

    if ex_head(parent_e) in (:function, :(->)) &&
       argindex == 2 &&
       (ex_head(parent_e) == :(->) || !isnothing(anonymous_signature(ex_args(parent_e)[1])))
        signature = ex_args(parent_e)[1]
        parameters = ex_head(parent_e) == :(->) ? signature : anonymous_signature(signature)
        FunctionDefinitionNode(
            parent_e,
            nothing,
            lambda_arguments(parameters),
            e,
            ex_meta(parent_e),
            do_callback ? "do" :
            ex_head(parent_e) == :(->) ? "arrow" : "anonymous-function"
        )
    elseif (parent_e |> ex_head) in (:function, :(=)) &&
           argindex > 1 &&
           ((result = get_function_head(parent_e |> expr_argument_getter(1))) |> !isnothing)  ## node is function body
        (fname, fargs) = result
        FunctionDefinitionNode(parent_e, fname, fargs, e, parent_e |> ex_meta)
    else
        (head, args) = e |> ex_parse
        meta = e |> ex_meta

        if head == :module
            o = module_args_offset(args)
            ModuleNode(e, args[2+o], args[1+o], args[3+o], meta)
        elseif head == :struct
            struct_name = definition_name(args[2])
            StructNode(e, struct_name, args[1], args[3], meta)
        elseif head == :ref
            if length(args) == 1
                # A read without an index; see `zero_index_reference`.
            elseif length(args) > 1
                index_references(e, meta)
            else
                throw(ArgumentError("Malformed reference: $e"))
            end
        elseif head == :(.) # Reference, parallel function call or function value
            dot = classify_dot_syntax(e)
            if dot.kind == :function_value
                # `(.+)` is a value, not a call; its call is the enclosing `:call`.
                IGNORED
            elseif dot.kind == :field
                narrowed_map(parse_ref(e)) do @nospecialize(pair)
                    name, referers = pair
                    reference_node(e, name, referers, meta)
                end
            else
                narrowed_map(parse_value_ref(args[1])) do @nospecialize(pair)
                    name, referers = pair
                    FunctionCallNode(e, name, referers, ex_args(args[2]), true, meta)
                end
            end
        elseif head in (:(=), Symbol(".=")) # Native assignment or in-place broadcast
            if head == :(=) && has_function_head(args[1])
                return IGNORED
            end

            c1head = args[1] |> ex_head
            if head == Symbol(".=") ||
               args[1] isa Symbol ||
               c1head == :(::) ||
               c1head == :(.) ||
               (c1head == :ref && length(args[1] |> ex_args) >= 1) ||
               c1head == :tuple
                target =
                    head == :(=) ? parse_target(args[1]) :
                    [
                        (name, refs, assignment_annotation(args[1], refs)) for
                        (name, refs) in parse_ref(args[1])
                    ]
                narrowed_map(target) do @nospecialize(pair)
                    name, referers, annotation = pair
                    if isnothing(name) &&
                       head != Symbol(".=") && !computed_reference(name, referers) ||
                       name == :_ ||
                       isnothing(name) && any(r -> r isa DestructuringReferer, referers)
                        IGNORED
                    else
                        AssignmentNode(e, name, referers, args[2], meta, annotation)
                    end
                end
            elseif c1head == :macrocall
                # An enclosing macro may transform this target (e.g. @. @view(...)=x).
                # Keep it opaque as an assignment, without expanding or binding macros.
                IGNORED
            elseif c1head == :curly
                # `Alias{T} = Vector{T}` declares a parametric type alias, as its
                # `const` form does; neither is an assignment joinpoint.
                IGNORED
            else
                throw(ArgumentError("Unsupported assignment target: $(args[1])"))
            end
        elseif head in UPDATE_ASSIGNMENT_HEADS || head in DOTTED_UPDATE_ASSIGNMENT_HEADS
            narrowed_map(parse_ref(args[1])) do @nospecialize(pair)
                name, referers = pair
                raw_head = string(head)
                op = Symbol(chop(startswith(raw_head, ".") ? raw_head[2:end] : raw_head))
                ReferenceAssignmentNode(e, name, referers, args[2], op, meta)
            end
        elseif head == :call
            parent_head = parent_e |> ex_head
            if parent_head != :function && parent_head != :do
                call_nodes(e, meta)
            else
                nothing
            end
        elseif head == :function
            if length(args) == 1 && args[1] isa Symbol
                nothing # `function f end` declares a function without methods
            elseif !isnothing(anonymous_signature(args[1])) # function (a, b) ... end
                IGNORED
            else
                !has_function_head(args[1]) &&
                    throw(ArgumentError("Unsupported function signature: $(args[1])"))
                IGNORED
            end
        elseif head == :macro
            c1head = args[1] |> ex_head
            c1args = args[1] |> ex_args
            if c1head == :call
                MacroDefinitionNode(e, c1args[1], args[2], meta)
            else
                throw(ArgumentError("Unsupported macro signature: $(args[1])"))
            end
        elseif head == :for
            c1head = args[1] |> ex_head
            if c1head == :(=)
                StdForNode(e, [args[1]], args[2], meta)
            elseif c1head == :block
                c1args = args[1] |> ex_args
                StdForNode(e, c1args, args[2], meta)
            else
                throw(ArgumentError("Unsupported for-loop range: $(args[1])"))
            end
        elseif head == :generator
            GeneratorNode(e, first(generator_iteration(args)), args[1], meta)
        elseif head == :do
            c1args = args[1] |> ex_args
            if do_target(args[1]) === :macrocall
                # Julia passes the callback to the macro as its first argument.
                return MacroCallNode(e, c1args[1], [args[2], c1args[3:end]...], meta)
            end
            call_nodes(e, meta)
        elseif head == :macrocall
            # A do block applied to this macro call is that macro call.
            ex_head(parent_e) == :do && argindex == 1 && return IGNORED
            MacroCallNode(e, args[1], args[3:end], meta)
        elseif is_dotted_operation(head, args)
            # `x .&& y` and `a .< b .< c` fuse into one broadcast: one call occurrence
            # for the whole operation, whose operands stay its children.
            operands = head == :comparison ? args[1:2:end] : args
            FunctionCallNode(e, dotted_operation_name(head, args), [], operands, true, meta)
        elseif head in (:using, :import, :abstract) || isnothing(head)
            nothing
        else
            # Other heads, including blocks, loops and literals, are transparent
            # containers; structure_index visits their children.
            IGNORED
        end
    end

end

"""Indices of executable AST arguments; signatures and quoted code are metadata."""
function executable_child_indices(ex::Expr, args = ex_args(ex))
    head = ex_head(ex)
    if head in (:quote, :inert, :using, :import, :export)
        return 1:0
    elseif head in (:function, :macro, :(->))
        # Signatures, including anonymous-function and do-block parameters, are metadata.
        return 2:length(args)
    elseif head == :module
        return (3+module_args_offset(args)):length(args)
    elseif head == :struct
        return 3:length(args)
    elseif head == :(=) && has_function_head(args[1])
        return 2:2
    elseif head == :macrocall
        return 3:length(args)
    end
    1:length(args)
end

"""Child positions where `=` declares a binding rather than performing an assignment
joinpoint. `parent_ex` and `argindex` locate `ex` in its parent; a struct that
`@kwdef` defines declares its field defaults in its body."""
function binding_children(ex::Expr, args = ex_args(ex), parent_ex = nothing, argindex = 0)
    head = ex_head(ex)
    n = length(args)
    head in (:let, :for) && return 1:min(1, n) # loop/let variables
    # Field defaults; a short-form inner constructor stays a definition, since its
    # children and extraction are the same as a declaration's.
    head == :struct &&
        kwdef_struct(parent_ex) &&
        argindex == length(ex_args(parent_ex)) &&
        return 3:min(3, n)
    head in (:generator, :filter) && return 2:n # comprehension ranges
    head in (:global, :local, :const, :tuple) && return 1:n # declarations and named-tuple fields
    head == :macrocall && n >= 3 && return macro_binding_children(args, n)
    1:0
end

const LOGGING_MACROS =
    (Symbol("@debug"), Symbol("@info"), Symbol("@warn"), Symbol("@error"))

"""The arguments of a Base macro whose `name = value` arguments declare names rather
than assign: the members of `@enum`, the keywords after the message of a logging
macro, and a documented assignment, which `@doc` binds itself."""
function macro_binding_children(args, n)
    name = args[1]
    is_base_macro(name, Symbol("@enum"), (Base, Base.Enums)) && return 3:n
    any(
        sym -> is_base_macro(name, sym, (Base, Base.CoreLogging, Logging)),
        LOGGING_MACROS
    ) && return 4:n
    is_base_macro(name, Symbol("@logmsg"), (Base, Base.CoreLogging, Logging)) && return 5:n
    is_base_macro(name, Symbol("@doc"), (Core, Base)) &&
        n == 4 &&
        ex_isexpr(args[4], :(=)) &&
        !has_function_head(args[4]) &&
        return 4:4
    1:0
end

"""Whether child `i` of `ex` is a storage target that cannot be replaced by a value."""
function is_target_child(ex::Expr, i, target)
    head = ex_head(ex)
    i == 1 &&
        (
            head in (:(=), Symbol(".=")) ||
            head in UPDATE_ASSIGNMENT_HEADS ||
            head in DOTTED_UPDATE_ASSIGNMENT_HEADS
        ) &&
        return true
    # Destructuring and typed targets keep their elements in target position.
    target && (head in (:tuple, :(...)) || head == :(::) && i == 1)
end

"""Indexed or field targets are stored into, not read as reference joinpoints."""
is_reference_target(ex) =
    ex_isexpr(ex, :ref) ||
    ex_isexpr(ex, :(.)) && length(ex_args(ex)) == 2 && ex_args(ex)[2] isa QuoteNode

"""Number of Expr and leaf nodes in `x` outside quoted code and imports, an upper bound
on indexed positions; `counted = false` counts none. Sets `generated` when any node
outside quoted code is a `@generated` marker, and records in `extended` whether each
leaf and parent type pair outside quoted code has its own `extract` method. The index
never extracts inside `:quote` or `:inert`, and `contains_generated_marker` skips them."""
function ast_scan(
    x::Expr,
    generated::Base.RefValue{Bool},
    extended::Dict{Tuple{Type, Type}, Bool},
    counted::Bool = true
)
    (x.head === :quote || x.head === :inert) && return counted ? 1 : 0
    n = 1
    if (x.head === :macrocall || x.head === :aj) && !generated[]
        generated[] = generated_marker_or_malformed(x)
    end
    # Indexing does not enter imports, but the scan still detects markers and extensions.
    inner = counted && !(x.head in (:using, :import, :export))
    for a in x.args
        m = a isa Expr ? ast_scan(a, generated, extended, inner) : leaf_scan(a, x, extended)
        inner && (n += m)
    end
    counted ? n : 0
end
ast_scan(@nospecialize(x), ::Base.RefValue{Bool}, extended::Dict{Tuple{Type, Type}, Bool}) =
    leaf_scan(x, nothing, extended)

# Extensions may be typed on the parent, so the lookup uses the parent's type as extract
# receives it; an ambiguous lookup counts as an extension.
function leaf_scan(
    @nospecialize(x),
    @nospecialize(parent),
    extended::Dict{Tuple{Type, Type}, Bool}
)
    x isa PLAIN_LEAF && return 1
    get!(extended, (typeof(x), typeof(parent))) do
        try
            which(extract, Tuple{typeof(x), typeof(parent), Int}) !==
            which(extract, Tuple{Any, Any, Int})
        catch err
            err isa ErrorException || rethrow()
            true
        end
    end
    1
end

# A malformed macro call counts as a marker: bodies are then checked as before.
@noinline generated_marker_or_malformed(x) =
    try
        is_generated_marker(x)
    catch err
        is_fatal_exception(err) && rethrow()
        true
    end

"""Occurrences by `_ajid`, read as `(position, type)`. Ids are `"1"`, `"2"`, … in index
order, so each occurrence is stored at its number and found without hashing the id.

An occurrence keeps its arena node; its position tuple is built when it is read, since
most extracted occurrences are never selected and deep tuples cost their depth.
"""
struct OccurrenceTable <: AbstractDict{String, Tuple{Tuple, ExprType}}
    arena::PositionArena
    nodes::Vector{Int}
    types::Vector{ExprType}
    # Entries already read, by number; unassigned until then. Selections read the same
    # occurrences again, so each entry is built and boxed once.
    entries::Vector{Tuple{Tuple, ExprType}}
end

OccurrenceTable(arena::PositionArena, nodes::Vector{Int} = Int[]) =
    OccurrenceTable(arena, nodes, ExprType[], Tuple{Tuple, ExprType}[])

"""Position and joinpoint of occurrence number `n`."""
function occurrence_entry(t::OccurrenceTable, n::Int)
    entries = t.entries
    length(entries) < length(t.types) && resize!(entries, length(t.types))
    isassigned(entries, n) || (entries[n] = (arena_tuple(t.arena, t.nodes[n]), t.types[n]))
    entries[n]
end

"""The number of occurrence `id`, or 0. Only canonical ids match, as Dict keys would."""
function occurrence_number(t::OccurrenceTable, id::AbstractString)
    n = tryparse(Int, id)
    isnothing(n) || n < 1 || n > length(t.types) || ncodeunits(id) != ndigits(n) ? 0 : n
end
occurrence_number(::OccurrenceTable, @nospecialize(id)) = 0

Base.length(t::OccurrenceTable) = length(t.types)
Base.haskey(t::OccurrenceTable, id) = occurrence_number(t, id) != 0
function Base.get(t::OccurrenceTable, id, default)
    n = occurrence_number(t, id)
    n == 0 ? default : occurrence_entry(t, n)
end
function Base.getindex(t::OccurrenceTable, id)
    n = occurrence_number(t, id)
    n == 0 && throw(KeyError(id))
    occurrence_entry(t, n)
end
function Base.iterate(t::OccurrenceTable, n = 1)
    n > length(t.types) && return nothing
    (string(n) => occurrence_entry(t, n), n + 1)
end

"""Append occurrence number `id` (the next number) at arena node `node`."""
function set_occurrence!(
    occurrences::OccurrenceTable,
    id::Int,
    node::Int,
    @nospecialize(type)
)
    type isa ExprType || throw(TypeError(:set_occurrence!, "", ExprType, type))
    # `structure_index` numbers ids with its counter, so `id` is the next number.
    push!(occurrences.types, type::ExprType)
    push!(occurrences.nodes, node)
    occurrences
end

"""State of one `structure_index` walk; `visit_index!` reads and appends to it."""
mutable struct IndexWalk{U}
    on_unsupported::U
    plan::Union{Nothing, WalkPlan}
    occurrences::OccurrenceTable
    parents::Vector{Int}
    order::Vector{Int}
    counter::Base.RefValue{Int}
    # Positions are arena node numbers (see position.jl).
    arena::PositionArena
    do_nodes::Set{Int}
    generated_bodies::Dict{Int, Any}
    locations::LocationTable
    # The last line node file and its text, converted once for a run of lines.
    file_symbol::Symbol
    file_text::String
    # The last file written as `_ajfile` and its `source_file_key`.
    key_file::Union{Nothing, String}
    file_key::Union{Nothing, String}
    # Whether the input has a generated marker; without one no body contains one.
    generated_markers::Bool
    # The outermost known wrapper (`@doc`, `@inline`) of the generated marker below.
    generated_wrapper::Any
    # Whether each function body met by a marker scan has a generated marker; made when
    # a scan meets the first one (see `contains_generated_marker!`).
    marker_bodies::Union{Nothing, IdDict{Expr, Bool}}
    # Whether reads without an index are occurrences; see `zero_index_reference`.
    zero_index_reads::Bool
    # Those reads by `(position, parent, type, xml)`, numbered after the walk so the
    # other occurrences keep the ids of an index without them; `-k` stands for the
    # k-th until then.
    deferred::Vector{Tuple{Int, Int, ExprType, Union{Nothing, EzXML.Node}}}
    # Whether undotted short-circuit expressions and chained comparisons are
    # occurrences; see `operation_occurrence`. They are deferred as those reads are.
    operations::Bool
    # Whether the defaults of named definitions are occurrences, and their sites by the
    # arena node of the definition until its body is visited; see
    # `number_default_arguments!`. They are deferred as operations are.
    default_arguments::Bool
    default_sites::Union{Nothing, Dict{Int, Any}}
end

"""Whether the occurrence at `ex` is one only an opt-in index has, numbered after the
others (`number_deferred!`)."""
opt_in_occurrence(w::IndexWalk, @nospecialize(ex)) =
    w.zero_index_reads && zero_index_read(ex) || w.operations && operation_syntax(ex)

"""`string(file)` for a line node file, reused while the file stays the same."""
function index_file(w::IndexWalk, file)
    file isa Symbol || return string(file)
    file === w.file_symbol && return w.file_text
    w.file_symbol = file
    w.file_text = string(file)
end

"""`source_file_key(file)`, reused while the file stays the same."""
function index_file_key(w::IndexWalk, file::Union{Nothing, String})
    isnothing(file) && return nothing
    file === w.key_file && return w.file_key
    w.key_file = file
    w.file_key = source_file_key(file)
end

# A do expression's second argument is its callback, and that callback's second
# argument is its body; a generated marker's third argument's second is its body.
index_do_body(w::IndexWalk, id::Int) = arena_grandparent(w.arena, id, 2, 2) in w.do_nodes
index_generated_body(w::IndexWalk, id::Int) =
    get(w.generated_bodies, arena_grandparent(w.arena, id, 3, 2), nothing)

"""Whether the body of definition `type`, extracted at `ex`, has a generated marker.
`extract` copies `ex` into the body, so the scan reads `ex` and shares its results
with the definitions nested in it."""
function index_body_marker(w::IndexWalk, ex, type::FunctionDefinitionNode)
    ex isa Expr || return contains_generated_marker(type.body_expr)
    contains_generated_marker!(w, ex)
end

"""Build one XML view and stable AST-position mapping before any advice is inserted.

With a `plan`, no XML is built: only nodes the plan can select, or whose extraction
may fail, are extracted (see `walk_extracts`), and selection uses `selected_ids!` with
the caches in `lookup`.
Either way `parents` holds each occurrence's nearest enclosing occurrence, as its XML
parent element (0 for none), and `order` the occurrences in XML document order.
"""
function structure_index(
    st;
    on_unsupported = nothing,
    plan::Union{Nothing, WalkPlan} = nothing,
    zero_index_reads::Bool = false,
    operations::Bool = false,
    default_arguments::Bool = false
)
    arena = PositionArena()
    locations = LocationTable(arena)
    w = IndexWalk(
        on_unsupported,
        plan,
        OccurrenceTable(arena, locations.occurrence_nodes),
        Int[],
        Int[],
        Ref(0),
        arena,
        Set{Int}(),
        Dict{Int, Any}(),
        locations,
        Symbol(""),
        "",
        nothing,
        nothing,
        false,
        nothing,
        nothing,
        zero_index_reads || !isnothing(plan) && plan.zero_index,
        Tuple{Int, Int, ExprType, Union{Nothing, EzXML.Node}}[],
        operations || !isnothing(plan) && plan.operations,
        default_arguments,
        nothing
    )
    generated = Ref(false)
    extended = Dict{Tuple{Type, Type}, Bool}()
    nodes = ast_scan(st, generated, extended)
    w.generated_markers = generated[]
    # An extension kind may write any XML element, so predicates cannot select it.
    any(values(extended)) && (plan = w.plan = nothing)
    sizehint!(w.locations.files, nodes)
    sizehint!(w.locations.lines, nodes)
    sizehint!(arena.parents, nodes)
    sizehint!(arena.indices, nodes)
    root = isnothing(plan) ? EzXML.ElementNode("joinpoint") : nothing
    visit_index!(w, st, nothing, 1, 1, root, 0, nothing, nothing, false, 0, 0, 0, false)
    isempty(w.deferred) || number_deferred!(w)
    doc = nothing
    lookup = nothing
    if isnothing(plan)
        doc = EzXML.XMLDocument()
        EzXML.setroot!(doc, root)
    else
        lookup = SelectionLookup()
    end
    (; doc, w.occurrences, w.locations, w.parents, w.order, lookup)
end

"""Number the deferred occurrences after the others, in document order, and replace
their placeholders in the parents and the order."""
function number_deferred!(w::IndexWalk)
    n = w.counter[]
    number(id) = id < 0 ? n - id : id
    for (k, (path, parent, type, node)) in enumerate(w.deferred)
        set_occurrence!(w.occurrences, n + k, path, type)
        push!(w.parents, number(parent))
        isnothing(node) || (node["_ajid"] = string(n + k))
    end
    w.counter[] = n + length(w.deferred)
    map!(number, w.parents, w.parents)
    map!(number, w.order, w.order)
    w
end

"""`file` and `line` after reading `node`, if it is a line node."""
function location_after(w::IndexWalk, @nospecialize(node), file, line)
    node isa LineNumberNode || return (file, line)
    (isnothing(node.file) ? file : index_file(w, node.file), Int(node.line))
end

"""The location of an expression with arguments `args`: its first line node, or the
inherited location."""
function own_location(w::IndexWalk, args, file, line)
    first_line = findfirst(a -> a isa LineNumberNode, args)
    isnothing(first_line) ? (file, line) : location_after(w, args[first_line], file, line)
end

"""Number the positions down to each default's right-hand side in the signature of
definition `ex` at arena node `path`, before its body's, so that positions stay in order.
Signatures are otherwise not visited, so nothing inside a default becomes an occurrence.
The sites are kept by `path` until the body's definition occurrence adds them
(`index_default_arguments!`)."""
function number_default_arguments!(
    w::IndexWalk,
    ex::Expr,
    path::Int,
    file::Union{Nothing, String},
    line::Union{Nothing, Int}
)
    sites = default_argument_sites(ex)
    isempty(sites) && return
    numbered = Pair{Tuple, Int}[] # arena nodes on the path to the previous site
    found = Tuple{Int, Any, ArgumentSpec, Bool, Int}[]
    for (at, spec, keyword, position) in sites
        id = path
        rhs = ex
        site_file, site_line = file, line
        for depth in eachindex(at)
            args = ex_args(rhs)
            # A line node before this child, then the child's own, as `visit_index!` reads.
            for sibling in view(args, 1:(at[depth]-1))
                site_file, site_line = location_after(w, sibling, site_file, site_line)
            end
            rhs = args[at[depth]]
            site_file, site_line = own_location(w, ex_args(rhs), site_file, site_line)
            prefix = at[1:depth]
            if depth <= length(numbered) && first(numbered[depth]) == prefix
                id = last(numbered[depth])
                continue
            end
            resize!(numbered, depth - 1)
            id = arena_child!(w.arena, id, at[depth])
            location_push!(w.locations, site_file, site_line)
            push!(numbered, prefix => id)
        end
        push!(found, (id, rhs, spec, keyword, position))
    end
    isnothing(w.default_sites) && (w.default_sites = Dict{Int, Any}())
    w.default_sites[path] = found
    nothing
end

"""Add the defaults numbered for the definition whose body is at arena node `path`, of
named definition `definition` with XML element `node` and occurrence `enclosing`, as
`DefaultArgumentNode` occurrences. They are deferred as operations are."""
function index_default_arguments!(
    w::IndexWalk,
    definition::FunctionDefinitionNode,
    path::Int,
    node::Union{Nothing, EzXML.Node},
    enclosing::Int
)
    isnothing(w.default_sites) && return
    found = pop!(w.default_sites, w.arena.parents[path], nothing)
    isnothing(found) && return
    owner = string(definition.name)
    for (id, rhs, spec, keyword, position) in found
        type = DefaultArgumentNode(rhs, owner, spec.symbol, keyword, position)
        xmlnode = isnothing(node) ? nothing : to_xml(type)
        push!(w.deferred, (id, enclosing, type, xmlnode))
        push!(w.order, -length(w.deferred))
        if !isnothing(xmlnode)
            default_file, default_line = location_at(w.locations, id)
            key = index_file_key(w, default_file)
            isnothing(key) || (xmlnode["_ajfile"] = key)
            isnothing(default_line) || (xmlnode["_ajline"] = string(default_line))
            EzXML.link!(node, xmlnode)
        end
    end
    nothing
end

# The state is mutable, so the dynamically dispatched recursion passes it without a copy.
function visit_index!(
    w::IndexWalk,
    ex,
    parent_ex,
    argindex::Int,
    path::Int,
    xmlparent::Union{Nothing, EzXML.Node},
    occurrence_parent::Int,
    file::Union{Nothing, String},
    line::Union{Nothing, Int},
    binding::Bool,
    macro_depth::Int,
    function_depth::Int,
    struct_depth::Int,
    target::Bool
)
    arena = w.arena
    xml = isnothing(w.plan)
    # Tracked by occurrence, since ASTs can share Expr objects.
    if ex_isexpr(ex, :do)
        push!(w.do_nodes, path)
    end
    if ex isa Expr
        args = ex_args(ex)
        file, line = own_location(w, args, file, line)
    end
    if w.generated_markers && ex_isexpr(ex, :macrocall)
        marker = generated_wrapped_marker(ex)
        wrapper = w.generated_wrapper
        if !isnothing(marker) && (isnothing(wrapper) || wrapper.marker !== marker)
            w.generated_wrapper = (; marker, path, macro_depth)
        end
    end
    if is_generated_marker(ex) && length(ex_args(ex)) == 3
        # A wrapped definition is woven at its outermost wrapper and rewrapped.
        wrapper = w.generated_wrapper
        wrapped = !isnothing(wrapper) && wrapper.marker === ex
        wrapped && (w.generated_wrapper = nothing)
        depth = wrapped ? wrapper.macro_depth : macro_depth
        def = ex_args(ex)[3]
        if ex_head(def) in (:function, :(=)) && length(ex_args(def)) == 2
            reason =
                struct_depth > 0 ?
                "Generated execution inside a type/constructor scope is unsupported" :
                depth > 0 ?
                "Generated execution inside an unexpanded enclosing macro is unsupported" :
                function_depth > 0 ? "Nested generated definitions are unsupported" : ""
            w.generated_bodies[path] = (;
                macro_position = arena_tuple(arena, wrapped ? wrapper.path : path),
                reason
            )
        end
    end
    location_push!(w.locations, file, line)
    # `global x += 1` declares `x` as `global x = 1` does; neither is a joinpoint. In
    # other binding positions, such as a tuple element, an update runs.
    declared = !isnothing(parent_ex) && ex_head(parent_ex) in (:global, :local)
    declaration =
        binding && ex_isexpr(ex, :(=)) ||
        declared && (
            ex_head(ex) in UPDATE_ASSIGNMENT_HEADS ||
            ex_head(ex) in DOTTED_UPDATE_ASSIGNMENT_HEADS
        )
    types =
        declaration ||
        target && is_reference_target(ex) ||
        !xml && !walk_extracts(w.plan, ex, parent_ex, argindex) ? nothing :
        try
            w.zero_index_reads && zero_index_read(ex) ? zero_index_reference(ex) :
            w.operations && operation_syntax(ex) ? operation_occurrence(ex) :
            extract(ex, parent_ex, argindex; do_callback = index_do_body(w, path))
        catch err
            if !isnothing(w.on_unsupported) &&
               err isa ArgumentError &&
               startswith(err.msg, "Unsupported")
                w.on_unsupported(
                    err,
                    JoinPointLocation(arena_tuple(arena, path), file, line, Symbol[])
                )
                nothing
            else
                rethrow()
            end
        end
    types = types isa Array ? types : (types,)
    parent = xmlparent
    enclosing = occurrence_parent
    # The first occurrence here encloses the children's; later ones follow them.
    first_id = last_id = 0
    defaults = nothing
    for type in types
        (isnothing(type) || type isa IgnoreNode) && continue
        w.default_arguments &&
            type isa FunctionDefinitionNode &&
            !isnothing(type.name) &&
            isnothing(type.syntax) &&
            isnothing(type.generated) &&
            isnothing(index_generated_body(w, path)) &&
            (defaults = type)
        if type isa FunctionDefinitionNode
            info = index_generated_body(w, path)
            if isnothing(info) && w.generated_markers && index_body_marker(w, ex, type)
                info = (;
                    macro_position = nothing,
                    reason = "Optionally generated execution is unsupported"
                )
            end
            if !isnothing(info)
                type = FunctionDefinitionNode(
                    type.full_expr,
                    type.name,
                    type.arg_exprs,
                    type.body_expr,
                    type.attributes,
                    type.syntax,
                    info
                )
            end
        end
        node = xml ? to_xml(type) : nothing
        deferred = opt_in_occurrence(w, ex)
        if deferred
            push!(w.deferred, (path, occurrence_parent, type, node))
            id = -length(w.deferred)
        else
            id = w.counter[] += 1
            # The table shares its nodes with `w.locations.occurrence_nodes`.
            set_occurrence!(w.occurrences, id, path, type)
            push!(w.parents, occurrence_parent)
        end
        if xml
            deferred || (node["_ajid"] = string(id))
            # The source location as `InSourceFile` and `AtSource` compare it.
            key = index_file_key(w, file)
            isnothing(key) || (node["_ajfile"] = key)
            isnothing(line) || (node["_ajline"] = string(line))
            EzXML.link!(xmlparent, node)
            parent === xmlparent && (parent = node)
        end
        if first_id == 0
            first_id = id
            enclosing = id
            push!(w.order, id)
        end
        last_id = id
    end
    # Construction operations and returned quoted code are not runtime sites.
    if !isnothing(index_generated_body(w, path))
        append!(w.order, (first_id+1):last_id)
        return
    end
    isnothing(defaults) || index_default_arguments!(w, defaults, path, parent, enclosing)
    w.default_arguments &&
        !declaration &&
        ex_head(ex) in (:function, :(=)) &&
        length(args) >= 2 &&
        has_function_head(args[1]) &&
        number_default_arguments!(w, ex, path, file, line)
    if ex isa Expr
        # A binding's left side is a declaration; only its value is executable code.
        # The type of a typed target or declaration (`x::T = v`, `local x::T`) is
        # syntax, as a signature's annotation is.
        children =
            declaration ? (2:2) :
            ex_isexpr(ex, :(::)) && (target || declared) ? (1:min(1, length(args))) :
            executable_child_indices(ex, args)
        bindings = binding_children(ex, args, parent_ex, argindex)
        for i in children
            arg = args[i]
            if arg isa LineNumberNode
                isnothing(arg.file) || (file = index_file(w, arg.file))
                line = Int(arg.line)
            end
            child_binding = i in bindings || (binding && ex_isexpr(ex, :block))
            # Core's parser-generated doc annotation belongs to this module itself.
            # Remove only that edge's macro context, retaining any unknown ancestors
            # and all decorators applied directly to generated declarations.
            module_doc =
                ex_head(ex) == :macrocall &&
                length(args) == 4 &&
                args[1] isa GlobalRef &&
                args[1] == GlobalRef(Core, Symbol("@doc")) &&
                i == 4 &&
                ex_isexpr(arg, :module)
            # A macro's do callback is the macro's first argument.
            in_macro =
                ex_head(ex) == :macrocall && !module_doc ||
                ex_head(ex) == :do && i == 2 && do_target(args[1]) === :macrocall
            if !xml && arg isa PLAIN_LEAF && !walk_extracts(w.plan, arg, ex, i)
                # A plain leaf the plan does not extract only takes a position and
                # location; visit_index! would do no more.
                arena_child!(arena, path, i)
                location_push!(w.locations, file, line)
                continue
            end
            visit_index!(
                w,
                arg,
                ex,
                i,
                arena_child!(arena, path, i),
                parent,
                enclosing,
                file,
                line,
                child_binding,
                macro_depth + (in_macro ? 1 : 0),
                function_depth + (
                    ex_head(ex) in (:function, :(->), :macro) ||
                    ex_head(ex) == :(=) && has_function_head(args[1]) ? 1 : 0
                ),
                struct_depth + (ex_head(ex) == :struct ? 1 : 0),
                is_target_child(ex, i, target)
            )
        end
    end
    append!(w.order, (first_id+1):last_id)
    nothing
end

"""The selection result cached under `key` in `queries`, computed by `f` and stored when
absent. Every XML selection reads its cache through this function, so a cache type can
count and bound what is stored."""
cached_selection!(f, queries, key) = get!(f, queries, key)

function selected_nodes!(index, xpath::String, queries)
    cached_selection!(queries, (:xpath, xpath)) do
        nodes = EzXML.findall(xpath, index.doc)
        for node in nodes
            EzXML.iselement(node) &&
            haskey(node, "_ajid") &&
            haskey(index.occurrences, node["_ajid"]) ||
                throw(ArgumentError("XPath must select joinpoint elements: $xpath"))
        end
        nodes
    end
end

selected_nodes!(index, pc::Pointcut, queries) =
    selected_nodes!(index, to_xpath(pc), queries)
Base.@nospecializeinfer selected_nodes!(index, @nospecialize(pc::KeyedPointcut), queries) =
    selected_nodes!(index, pc, queries, selection_key(pc))
# The selection of `pc` under its key `key`; a selector's own key is not read.
selected_nodes!(index, pc::Pointcut, queries, key) = selected_nodes!(index, pc, queries)

"""Occurrences selected by `pc`: numbers in a walk index, XML elements otherwise."""
Base.@nospecializeinfer select_occurrences!(index, @nospecialize(pc), queries) =
    isnothing(index.doc) ? selected_ids!(index, pc, queries) :
    selected_nodes!(index, pc, queries)

"""Occurrence number of a selected XML element or number."""
occurrence_id(node::EzXML.Node) = parse(Int, node["_ajid"])
occurrence_id(id::Int) = id

"""Position and joinpoint of a selected occurrence. XML elements are read by their id
from `index.occurrences`, which tools may replace with another table."""
selected_occurrence_value(index, node::EzXML.Node) = index.occurrences[node["_ajid"]]
selected_occurrence_value(index, id::Int) = occurrence_entry(index.occurrences, id)

"""Nodes selected by `pc` sorted by numeric ID; a repeated ID keeps its last node, as a
Dict would. Composite results already are; others are ordered once per query cache.
The second value is their IDs when they were just read, else `nothing`."""
Base.@nospecializeinfer sorted_selected_nodes!(
    index,
    @nospecialize(pc::Union{CompositePointcut, ExceptPointcut}),
    queries,
    key
) = (selected_nodes!(index, pc, queries, key), nothing)
function sorted_selected_nodes!(index, pc::Pointcut, queries, key)
    computed_ids = Ref{Union{Nothing, Vector{Int}}}(nothing)
    sorted_nodes = cached_selection!(queries, (:numeric, key)) do
        nodes = selected_nodes!(index, pc, queries, key)
        node_ids = map(occurrence_id, nodes)
        # Document order often is numeric order; then the cache keeps one array.
        if all(
            node_index -> node_ids[node_index] < node_ids[node_index+1],
            1:(length(node_ids)-1)
        )
            computed_ids[] = node_ids
            return nodes
        end
        sort_order = sortperm(node_ids)
        keep_last = [
            sorted_index == length(sort_order) ||
                node_ids[sort_order[sorted_index+1]] != node_ids[node_index] for
            (sorted_index, node_index) in enumerate(sort_order)
        ]
        retained_indices = sort_order[keep_last]
        computed_ids[] = node_ids[retained_indices]
        nodes[retained_indices]
    end
    (sorted_nodes, computed_ids[])
end

# Each element has its own id, so elements compare by pointer without reading ids.
node_pointers(nodes) = Set(node.ptr for node in nodes)

"""ID at `position`, from `node_ids` when they were read; `typemax(Int)` past the end."""
selected_node_id(nodes, node_ids, position) =
    position > length(nodes) ? typemax(Int) :
    isnothing(node_ids) ? occurrence_id(nodes[position]) : node_ids[position]

"""The first index from `lower_index` whose node in numeric-order `nodes` has ID
`target_id` or more, and that node's ID. Reading an ID parses an attribute, so the
small side of a merge gallops through the large one: a short gap reads few IDs and
a long one is skipped by bisection."""
function find_node_id_at_least(nodes, node_ids, lower_index, target_id)
    upper_index, step, found_id = lower_index, 1, typemax(Int)
    while upper_index <= length(nodes)
        found_id = selected_node_id(nodes, node_ids, upper_index)
        found_id >= target_id && break
        lower_index = upper_index + 1
        upper_index += step
        step *= 2
    end
    upper_index > length(nodes) &&
        ((upper_index, found_id) = (length(nodes) + 1, typemax(Int)))
    while lower_index < upper_index
        middle_index = (lower_index + upper_index) >>> 1
        middle_id = selected_node_id(nodes, node_ids, middle_index)
        middle_id < target_id ? (lower_index = middle_index + 1) :
        ((upper_index, found_id) = (middle_index, middle_id))
    end
    (lower_index, found_id)
end

"""Both sides of `pc`, of key `key`, in numeric order with their IDs if read, the
shorter first, and whether the shorter is the right side."""
Base.@nospecializeinfer function ordered_merge_operands!(
    index,
    @nospecialize(pc),
    queries,
    key
)
    left_selection = sorted_selected_nodes!(index, getfield(pc, :left), queries, key.left)
    right_selection =
        sorted_selected_nodes!(index, getfield(pc, :right), queries, key.right)
    length(left_selection[1]) < length(right_selection[1]) ?
    (left_selection..., right_selection..., false) :
    (right_selection..., left_selection..., true)
end

# The merges take the sides as arguments, so each ID representation compiles its own loop.
function intersect_nodes(
    shorter_nodes,
    shorter_ids,
    longer_nodes,
    longer_ids,
    shorter_is_right
)
    result_nodes = EzXML.Node[]
    longer_index = 1
    longer_id = selected_node_id(longer_nodes, longer_ids, longer_index)
    for shorter_index in eachindex(shorter_nodes)
        shorter_id = selected_node_id(shorter_nodes, shorter_ids, shorter_index)
        longer_id < shorter_id && (
            (longer_index, longer_id) = find_node_id_at_least(
                longer_nodes,
                longer_ids,
                longer_index + 1,
                shorter_id
            )
        )
        longer_index > length(longer_nodes) && break
        # An ID on both sides keeps the right node.
        longer_id == shorter_id && push!(
            result_nodes,
            shorter_is_right ? shorter_nodes[shorter_index] : longer_nodes[longer_index]
        )
    end
    result_nodes
end

function union_nodes(shorter_nodes, shorter_ids, longer_nodes, longer_ids, shorter_is_right)
    # Merge in numeric ID order; an ID on both sides keeps the right node.
    result_nodes = EzXML.Node[]
    sizehint!(result_nodes, length(shorter_nodes) + length(longer_nodes))
    longer_index = 1
    longer_id = selected_node_id(longer_nodes, longer_ids, longer_index)
    for shorter_index in eachindex(shorter_nodes)
        shorter_id = selected_node_id(shorter_nodes, shorter_ids, shorter_index)
        if longer_id < shorter_id
            next_longer_index, longer_id = find_node_id_at_least(
                longer_nodes,
                longer_ids,
                longer_index + 1,
                shorter_id
            )
            append!(result_nodes, @view longer_nodes[longer_index:(next_longer_index-1)])
            longer_index = next_longer_index
        end
        if longer_id == shorter_id
            push!(
                result_nodes,
                shorter_is_right ? shorter_nodes[shorter_index] :
                longer_nodes[longer_index]
            )
            longer_index += 1
            longer_id = selected_node_id(longer_nodes, longer_ids, longer_index)
        else
            push!(result_nodes, shorter_nodes[shorter_index])
        end
    end
    append!(result_nodes, @view longer_nodes[longer_index:end])
end

Base.@nospecializeinfer selected_nodes!(
    index,
    @nospecialize(pc::CompositePointcut),
    queries,
    key
) = cached_selection!(
    KeyedSelection(merge_selected_nodes, index, pc, queries, key),
    queries,
    key
)
Base.@nospecializeinfer merge_selected_nodes(index, @nospecialize(pc), queries, key) =
    pc isa UnionPointcut ?
    union_nodes(ordered_merge_operands!(index, pc, queries, key)...) :
    intersect_nodes(ordered_merge_operands!(index, pc, queries, key)...)

"""Places of the occurrences of an index in its document order: `rank[id]` is the place
of occurrence `id` in `order` and `last[id]` the place of the last occurrence it
encloses, so the occurrences strictly enclosed by `id` are those placed in
`rank[id]+1:last[id]`. `candidates` keeps, by selection key, the places of a selection,
or `nothing` when they are not increasing."""
struct DocumentRanks
    rank::Vector{Int}
    last::Vector{Int}
    candidates::Dict{Any, Union{Nothing, Vector{Int}}}
end

"""The places of the occurrences of `index`, or `nothing` when it has no complete order."""
function DocumentRanks(index)
    parents, order = index.parents, index.order
    length(order) == length(parents) || return nothing
    rank = zeros(Int, length(parents))
    for (k, id) in enumerate(order)
        1 <= id <= length(rank) && rank[id] == 0 || return nothing
        rank[id] = k
    end
    last = copy(rank)
    # An occurrence is placed after the one enclosing it, so a reverse pass sees it first.
    for k = length(order):-1:1
        id = order[k]
        parent = parents[id]
        parent == 0 && continue
        rank[parent] < k || return nothing
        last[parent] = max(last[parent], last[id])
    end
    DocumentRanks(rank, last, Dict{Any, Union{Nothing, Vector{Int}}}())
end

"""Places of the selection `candidate_nodes` of key `key`, kept per key;
`nothing` when they are not increasing."""
function candidate_document_ranks!(ranks::DocumentRanks, key, candidate_nodes)
    get!(ranks.candidates, key) do
        document_ranks = Int[ranks.rank[occurrence_id(node)] for node in candidate_nodes]
        all(i -> document_ranks[i] < document_ranks[i+1], 1:(length(document_ranks)-1)) ?
        document_ranks : nothing
    end
end

"""The `candidate_nodes`, placed at increasing `candidate_ranks`, that a scope occurrence
in `scope_nodes` strictly encloses, in their order. Enclosed places of one occurrence
are one interval, and two intervals are nested or apart, so each candidate is taken
at most once and candidates outside every interval are not visited."""
function enclosed_candidate_nodes(
    ranks::DocumentRanks,
    scope_nodes,
    candidate_nodes,
    candidate_ranks
)
    scope_intervals = Tuple{Int, Int}[
        (ranks.rank[id], ranks.last[id]) for id in map(occurrence_id, scope_nodes)
    ]
    sort!(scope_intervals)
    enclosed_nodes = EzXML.Node[]
    covered_through = 0
    for (scope_start, scope_end) in scope_intervals
        scope_end <= covered_through && continue
        first_candidate =
            searchsortedfirst(candidate_ranks, max(scope_start, covered_through) + 1)
        last_candidate = searchsortedlast(candidate_ranks, scope_end)
        append!(enclosed_nodes, @view candidate_nodes[first_candidate:last_candidate])
        covered_through = scope_end
    end
    enclosed_nodes
end

# Joins the fragments collected after `predicates[end]`, once per group: appending each
# one to the whole group would copy it again per condition.
function extend_last_predicate!(predicates::Vector{String}, continuation::Vector{String})
    isempty(continuation) && return
    pushfirst!(continuation, predicates[end])
    predicates[end] = join(continuation)
    empty!(continuation)
    nothing
end

# A filtered key is `(:filtered, base key, condition keys)`, and the key of `Within(scope)`
# is `(:within, scope key)`; see `selection_key(::FilteredPointcut)`. With `ranks` of the
# index, the candidates of one scope are taken from its intervals instead of every
# candidate being checked; the result is the same.
function selected_nodes!(
    index,
    pc::FilteredPointcut,
    queries,
    key,
    ranks::Union{Nothing, DocumentRanks} = nothing
)
    cached_selection!(queries, key) do
        # Evaluate and validate every scope against the original document, even when
        # the candidate set is empty. IDs identify XML occurrences, not AST positions.
        scope_selections = [
            selected_nodes!(index, condition.scope, queries, last(condition_key)) for
            (condition, condition_key) in zip(pc.conditions, key[3]) if condition isa Within
        ]
        candidates = selected_nodes!(index, pc.base, queries, key[2])
        # Dynamic conditions are decided at run time; statically they are true.
        predicates = String[]
        continuation = String[]
        previous_is_builtin = false
        has_custom_condition = false
        for condition in pc.conditions
            condition isa Union{Within, DynamicCondition} && continue
            predicate = "[" * condition_predicate(condition) * "]"
            # Adjacent built-in predicates share one evaluation: they cannot fail to
            # compile, and the self step leaves one node, so position() and last()
            # stay 1. Other conditions keep their own evaluation and its order.
            is_builtin = condition isa BuiltinCondition
            if is_builtin && previous_is_builtin
                push!(continuation, predicate)
            else
                extend_last_predicate!(predicates, continuation)
                push!(predicates, "self::*" * predicate)
            end
            previous_is_builtin = is_builtin
            has_custom_condition |= !is_builtin
        end
        extend_last_predicate!(predicates, continuation)
        # Only non-built-in conditions can throw, and only when evaluated on a candidate.
        has_empty_scope = any(isempty, scope_selections)
        has_empty_scope && !has_custom_condition && return EzXML.Node[]
        parents = index.parents
        # Built-in predicates cannot throw, so candidates outside a scope need not be
        # evaluated; the smallest scope gives the candidates and the others are checked.
        candidate_ranks =
            isnothing(ranks) ||
            isempty(scope_selections) ||
            has_empty_scope ||
            has_custom_condition ? nothing :
            candidate_document_ranks!(ranks, key[2], candidates)
        smallest_scope_index =
            isnothing(candidate_ranks) ? 0 : argmin(map(length, scope_selections))
        candidate_nodes =
            smallest_scope_index == 0 ? candidates :
            enclosed_candidate_nodes(
                ranks,
                scope_selections[smallest_scope_index],
                candidates,
                candidate_ranks
            )
        remaining_scopes =
            smallest_scope_index == 0 ? scope_selections :
            scope_selections[eachindex(scope_selections) .!= smallest_scope_index]
        smallest_scope_index != 0 &&
            isempty(predicates) &&
            isempty(remaining_scopes) &&
            return candidate_nodes
        scope_memberships =
            has_empty_scope ? WithinFlags[] :
            WithinFlags[
                scope_flags(parents, map(occurrence_id, nodes), length(candidate_nodes)) for
                nodes in remaining_scopes
            ]
        filter(candidate_nodes) do node
            all(predicate -> !isempty(EzXML.findall(predicate, node)), predicates) ||
                return false
            isempty(remaining_scopes) && return true
            has_empty_scope && return false
            id = occurrence_id(node)
            all(membership -> enclosed!(membership, parents, id), scope_memberships)
        end
    end
end

function selected_occurrences(
    index,
    selector::Union{String, Pointcut},
    queries = isnothing(index.doc) ? Dict{Any, Vector{Int}}() :
              Dict{Any, Vector{EzXML.Node}}()
)
    selected =
        selector isa String ? selected_nodes!(index, selector, queries) :
        select_occurrences!(index, selector, queries)
    [selected_occurrence_value(index, x) for x in selected]
end

function findpath(st, xpath::String)
    first.(selected_occurrences(structure_index(st), xpath))
end

"""Display paths built on one XML document. Paths are kept for returned nodes and, per
returned node, for its deepest ancestor reached a second time, where it branches off from
the nodes before it. Other ancestors keep only their segment, so the kept paths are at
most twice as long in total as the returned ones."""
struct DisplayPaths
    paths::Dict{Ptr{Cvoid}, String}
    segments::Dict{Ptr{Cvoid}, String}
    # Reused per call: the walk's keys and segments, from `node` upward.
    keys::Vector{Ptr{Cvoid}}
    parts::Vector{String}
end

"""Cache for paths of about `n` nodes."""
DisplayPaths(n::Integer = 0) = DisplayPaths(
    sizehint!(Dict{Ptr{Cvoid}, String}(), n),
    Dict{Ptr{Cvoid}, String}(),
    Ptr{Cvoid}[],
    String[]
)

"""Display path of `node`: the `/`-prefixed segments of it and its ancestors below
`joinpoint`."""
function xml_display_path(node, cache::DisplayPaths = DisplayPaths())
    (; paths, segments, keys, parts) = cache
    empty!(keys)
    empty!(parts)
    prefix = ""
    # Every ancestor of an element seen before has been seen as well.
    shared = 0
    while node.name != "joinpoint"
        key = Ptr{Cvoid}(node.ptr)
        path = get(paths, key, nothing)
        if !isnothing(path)
            prefix = path
            break
        end
        segment = get(segments, key, nothing)
        if isnothing(segment)
            segment = xml_display_segment(node)
            # `node` itself gets its path kept, so only ancestors need their segment.
            isempty(parts) || (segments[key] = segment)
        elseif shared == 0
            shared = length(parts) + 1
        end
        push!(keys, key)
        push!(parts, segment)
        node = EzXML.parentnode(node)
    end
    stop = shared == 0 ? length(parts) + 1 : shared
    if stop <= length(parts)
        prefix = paths[keys[stop]] = joined_display_path(prefix, parts, stop, length(parts))
    end
    stop == 1 && return prefix
    paths[keys[1]] = joined_display_path(prefix, parts, 1, stop - 1)
end

"""`prefix` followed by `/parts[i]`, for `i` from `hi` down to `lo`."""
function joined_display_path(prefix::String, parts::Vector{String}, lo::Int, hi::Int)
    lo == hi && return string(prefix, '/', parts[lo])
    size = ncodeunits(prefix) + (hi - lo + 1)
    for i = lo:hi
        size += ncodeunits(parts[i])
    end
    io = IOBuffer(; sizehint = size)
    write(io, prefix)
    for i = hi:-1:lo
        write(io, '/', parts[i])
    end
    String(take!(io))
end

function listepath(st; workingdir::String = pwd())
    modified = pre_weave(workingdir, false; copy = true)(st)
    index = structure_index(modified)
    nodes = EzXML.findall("//*[@_ajid]", index.doc)
    cache = DisplayPaths(length(nodes))
    [xml_display_path(node, cache) for node in nodes]
end

const NAMED_SELECTORS = Union{
    PointcutCallFunction,
    PointcutExecutionFunction,
    PointcutObject,
    PointcutAssignment,
    PointcutAssignmentMutable,
    PointcutSelector
}

# A dedicated selector with an exact Symbol name compiles to `//E[@name=L]R`, and the
# same selector without a name to `//E[true()]R` (`//E[@name]R` for functions), where
# R are attribute predicates without position. Its nodes are exactly the nodes of the
# generic path whose `name` attribute is the string `L` stands for, in document order.
# When several names share a generic path, it is evaluated once and its nodes are
# grouped by name, instead of evaluating every name on the whole index. Only the leaf
# selection cache entries that the candidates' evaluation would write are filled; a
# path already cached, a single name, or a generic path that fails is left to the
# ordinary evaluation.
function share_named_selections!(index, queries, selectors)
    groups = Dict{String, Vector{Tuple{String, String}}}()
    # Shared operands are examined once even in a composite DAG.
    named = (Base.IdSet{Pointcut}(), Set{String}())
    for pc in selectors
        try
            named_selections!(groups, named, queries, pc)
        catch err
            is_fatal_exception(err) && rethrow()
            # Ordinary selection reports a bad selector without interrupting its peers.
        end
    end
    for (generic, members) in groups
        length(members) > 1 || continue
        nodes = try
            selected_nodes!(index, generic, queries)
        catch err
            is_fatal_exception(err) && rethrow()
            continue
        end
        byname =
            Dict{String, Vector{EzXML.Node}}(name => EzXML.Node[] for (_, name) in members)
        for node in nodes
            haskey(node, "name") || continue
            list = get(byname, node["name"], nothing)
            isnothing(list) || push!(list, node)
        end
        for (xpath, name) in members
            queries[(:xpath, xpath)] = byname[name]
        end
    end
    nothing
end

named_selections!(groups, named, queries, pc) = nothing
function named_selections!(groups, named, queries, pc::Pointcut)
    leaves, xpaths = named
    pc in leaves && return
    push!(leaves, pc)
    if pc isa CompositePointcut
        named_selections!(groups, named, queries, pc.left)
        return named_selections!(groups, named, queries, pc.right)
    elseif pc isa ExceptPointcut
        named_selections!(groups, named, queries, pc.base)
        return named_selections!(groups, named, queries, pc.exclude)
    elseif pc isa FilteredPointcut
        named_selections!(groups, named, queries, pc.base)
        for c in pc.conditions
            c isa Within && named_selections!(groups, named, queries, c.scope)
        end
        return
    end
    pc isa NAMED_SELECTORS && pc.pattern isa Symbol || return
    xpath = to_xpath(pc)
    (xpath in xpaths || haskey(queries, (:xpath, xpath))) && return
    bracket = findfirst('[', xpath)
    startswith(xpath, "//") && !isnothing(bracket) && bracket > 3 || return
    element = xpath[3:(bracket-1)]
    all(c -> 'a' <= c <= 'z' || c == '_', element) || return
    prefix = "//" * element * "[" * name_predicate(pc.pattern) * "]"
    startswith(xpath, prefix) || return
    rest = xpath[(ncodeunits(prefix)+1):end]
    (occursin("position(", rest) || occursin("last(", rest)) && return
    generic = "//" * element * (element == "function" ? "[@name]" : "[true()]") * rest
    push!(xpaths, xpath)
    push!(get!(() -> Tuple{String, String}[], groups, generic), (xpath, string(pc.pattern)))
    nothing
end

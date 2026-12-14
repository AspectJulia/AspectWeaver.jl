# Selection by Julia predicates during one walk of the AST, without an XML document.
#
# Built-in pointcuts are decided from the extracted joinpoint values. Each predicate
# reads the same fields `base_xml`/`to_xml` turn into XML attributes and compares
# them as the pointcut's XPath compares those attributes, so both routes select the
# same occurrences in the same order. Pointcuts without such a predicate (PointcutXPath,
# extension pointcuts and conditions) keep the XML index.

"""Joinpoint kinds a weave can select, and the names that preselect frequent kinds.

The walk extracts a node only when the plan can select something there, or when
extraction may fail and must report as full indexing would. A kind with `*_any`
set is extracted everywhere; otherwise only where a Symbol name in `*_names` can
occur in the target's reference path.
"""
mutable struct WalkPlan
    call::Bool
    call_any::Bool
    call_names::Set{Symbol}
    ref::Bool
    ref_any::Bool
    ref_names::Set{Symbol}
    # Whether reads without an index, `r[]`, are occurrences; see `reads_zero_index`.
    zero_index::Bool
    # Whether undotted short-circuit expressions and chained comparisons are
    # occurrences; see `selects_operations`.
    operations::Bool
    # Whether the default values of named definitions are occurrences; see
    # `selects_default_arguments`. Their definitions are then extracted, since the walk
    # adds the defaults of a definition with its occurrence.
    default_arguments::Bool
    assign::Bool
    assign_any::Bool
    assign_names::Set{Symbol}
    func::Bool
    loop::Bool
    mod::Bool
    strct::Bool
end

WalkPlan() = WalkPlan(
    false,
    false,
    Set{Symbol}(),
    false,
    false,
    Set{Symbol}(),
    false,
    false,
    false,
    false,
    false,
    Set{Symbol}(),
    false,
    false,
    false,
    false
)

function plan_names!(names::Set{Symbol}, pattern, dotted::Bool)
    pattern isa Symbol || return true # nothing and substrings name any node
    push!(names, pattern)
    # A dotted operator call `.+` is selected by the name `+`.
    dotted && push!(names, Symbol("." * String(pattern)))
    false
end

"""Add what `pc` can select to `plan`; false when `pc` has no predicate here."""
plan_pointcut!(plan::WalkPlan, ::Pointcut) = false
function plan_pointcut!(plan::WalkPlan, pc::PointcutCallFunction)
    plan.call = true
    plan_names!(plan.call_names, pc.pattern, true) && (plan.call_any = true)
    true
end
function plan_pointcut!(
    plan::WalkPlan,
    ::Union{PointcutExecutionFunction, PointcutExecutionSyntax}
)
    plan.func = true
    true
end
function plan_pointcut!(
    plan::WalkPlan,
    pc::Union{PointcutAssignment, PointcutAssignmentMutable}
)
    plan.assign = true
    plan_names!(plan.assign_names, pc.pattern, false) && (plan.assign_any = true)
    true
end
function plan_pointcut!(plan::WalkPlan, pc::PointcutSelector)
    # Macro calls and definitions have no walk predicate; they keep the XML index.
    pc.kind in (:macro_call, :macro_definition) && return false
    if pc.kind in OPERATION_KINDS
        plan.operations = true
    elseif pc.kind in (:for, :generator)
        plan.loop = true
    elseif pc.kind == :update_assignment
        # Update assignments are always extracted; see walk_extracts.
    else
        plan.ref = true
        reads_zero_index(pc) && (plan.zero_index = true)
        plan_names!(plan.ref_names, pc.pattern, false) && (plan.ref_any = true)
    end
    true
end
function plan_pointcut!(plan::WalkPlan, ::PointcutDefaultArgument)
    plan.default_arguments = true
    true
end
function plan_pointcut!(plan::WalkPlan, pc::PointcutObject)
    pc.pctype == :module ? (plan.mod = true) : (plan.strct = true)
    true
end
plan_pointcut!(plan::WalkPlan, pc::CompositePointcut) =
    plan_pointcut!(plan, pc.left) && plan_pointcut!(plan, pc.right)
plan_pointcut!(plan::WalkPlan, pc::ExceptPointcut) =
    plan_pointcut!(plan, pc.base) && plan_pointcut!(plan, pc.exclude)
function plan_pointcut!(plan::WalkPlan, pc::FilteredPointcut)
    plan_pointcut!(plan, pc.base) || return false
    all(c -> plan_condition!(plan, c), pc.conditions)
end
plan_condition!(::WalkPlan, ::PointcutCondition) = false
plan_condition!(::WalkPlan, ::Union{BuiltinCondition, DynamicCondition}) = true
plan_condition!(plan::WalkPlan, c::Within) = plan_pointcut!(plan, c.scope)

"""Whether `pc`, or a scope or control-flow entry of its conditions, selects reads
without an index (`index_count = 0`). An index has those reads only when it is built
for such a selection (`structure_index(...; zero_index_reads = true)`)."""
reads_zero_index(::Pointcut) = false
reads_zero_index(pc::PointcutSelector) = pc.kind == :reference_array && pc.parameter === 0


"""Whether a pointcut of `aspects` selects reads without an index."""
aspects_read_zero_index(aspects) = any(a -> reads_zero_index(a.pointcut), aspects)

"""Whether `pc`, or a scope or control-flow entry of its conditions, selects undotted
short-circuit expressions or chained comparisons (`OPERATION_KINDS`). An index has those
occurrences only when it is built for such a selection
(`structure_index(...; operations = true)`), as for `reads_zero_index`."""
selects_operations(::Pointcut) = false
selects_operations(pc::PointcutSelector) = pc.kind in OPERATION_KINDS


"""Whether a pointcut of `aspects` selects short-circuit or comparison expressions."""
aspects_select_operations(aspects) = any(a -> selects_operations(a.pointcut), aspects)

"""Whether `pc`, or a scope or control-flow entry of its conditions, selects the default
values of arguments (`PointcutDefaultArgument`). An index has those occurrences only when
it is built for such a selection (`structure_index(...; default_arguments = true)`), as
for `selects_operations`. A walk plan selects them too (`WalkPlan.default_arguments`)."""
selects_default_arguments(::Pointcut) = false
selects_default_arguments(::PointcutDefaultArgument) = true


"""Whether a pointcut of `aspects` selects default values."""
aspects_select_default_arguments(aspects) =
    any(a -> selects_default_arguments(a.pointcut), aspects)

# Generate the same unspecialized recursion for each explicit leaf query; deeper
# composite trees must not compile a new method, as with `selection_key`.
for (query, condition) in (
    (:reads_zero_index, :condition_reads_zero_index),
    (:selects_operations, :condition_selects_operations),
    (:selects_default_arguments, :condition_selects_default_arguments)
)
    @eval begin
        Base.@nospecializeinfer $query(@nospecialize(pc::CompositePointcut)) =
            $query(getfield(pc, :left)) || $query(getfield(pc, :right))
        $query(pc::ExceptPointcut) = $query(pc.base) || $query(pc.exclude)
        $query(pc::FilteredPointcut) = $query(pc.base) || any($condition, pc.conditions)
        $condition(@nospecialize(c)) =
            c isa Within ? $query(c.scope) :
            c isa ControlFlowCondition ? $query(c.entry) : false
    end
end

"""A plan for every pointcut and control-flow entry of `aspects`, added to `plan`, or
`nothing` when one of them needs the XML index (`plan` may then be partly changed)."""
function walk_plan(aspects, plan::WalkPlan = WalkPlan())
    for aspect in aspects
        plan_pointcut!(plan, aspect.pointcut) || return nothing
        for condition in dynamic_conditions(aspect.pointcut)
            condition isa ControlFlowCondition || continue
            plan_pointcut!(plan, condition.entry) || return nothing
        end
    end
    plan
end

"""How a reference path, read as `parse_ref` reads it, meets `names`: 0 for no name in
`names`, 1 when one may match, 2 when `parse_ref` or a joinpoint constructor may fail.
A computed `T{...}` name may match by its text; `curly` gives its result. Only an
assignment `target` destructures a tuple; read as a value, a tuple is a computed base,
without names, as `parse_value_ref` reads it."""
function ref_path_names(
    @nospecialize(x),
    names::Set{Symbol},
    curly::Int,
    target::Bool = false
)
    x isa Symbol && return x in names ? 1 : 0
    x === nothing && return 2
    x isa Expr || return 0
    head = ex_head(x)
    args = ex_args(x)
    if head === :ref || head === :(::)
        isempty(args) && return 2
        # An indexed tuple is a computed base, without names.
        head === :ref && value_tuple(args[1]) && return 0
        return ref_path_names(args[1], names, curly, head === :(::) && target)
    elseif head === :(.)
        # A dotted function value `(.+)` is a computed base, without names.
        classify_dot_syntax(x).kind === :function_value && return 0
        length(args) < 2 && return 2
        args[2] isa QuoteNode || return 0
        value_tuple(args[1]) && return 0
        return ref_path_names(args[1], names, curly)
    elseif head === :tuple
        target || return 0
        found = 0
        for arg in args
            # A property target `(; a)` and a slurping one `(a, rest...)`, as `parse_target`.
            r =
                ex_head(arg) === :parameters ?
                Int(any(p -> property_target(p) in names, ex_args(arg))) :
                ref_path_names(
                    ex_head(arg) === :(...) ? ex_args(arg)[1] : arg,
                    names,
                    curly,
                    true
                )
            r == 2 && return 2
            found = max(found, r)
        end
        return found
    elseif head === :curly
        return curly
    end
    0
end

"""Whether the selection plan needs extraction of a reference path's names."""
function plan_ref_path(
    @nospecialize(x),
    wanted::Bool,
    any::Bool,
    names,
    curly::Int = 1,
    target::Bool = false
)
    r = ref_path_names(x, names, curly, target)
    r == 2 || wanted && (any || r == 1)
end

"""Leaves whose extraction is known to give nothing; others may have their own method."""
const PLAIN_LEAF = Union{
    Symbol,
    LineNumberNode,
    QuoteNode,
    GlobalRef,
    String,
    Char,
    Bool,
    Int,
    Float64,
    Nothing
}

function definition_name_ok(@nospecialize(x))
    x isa Symbol && return true
    ex_head(x) in (:curly, :(<:)) || return false
    args = ex_args(x)
    !isempty(args) && definition_name_ok(args[1])
end

function walk_call_extracts(plan, @nospecialize(ex))
    args, dot = selection_call_parts(ex)
    isempty(args) && return true
    wanted =
        !isnothing(dot) && dot.kind === :operator_call ?
        plan.call && (plan.call_any || dot.operator in plan.call_names) :
        plan_ref_path(args[1], plan.call, plan.call_any, plan.call_names)
    if call_operator(dot, args[1]) in PIPE_OPERATORS
        length(args) < 3 && return true
        wanted |= plan_ref_path(args[3], plan.call, plan.call_any, plan.call_names)
    end
    wanted
end

"""Whether the walk must call `extract` at `ex`: it may give an occurrence `plan` can
select, or extraction may fail. Mirrors the branches of `extract` and the constructors
it calls; any node where they could throw is extracted, so indexing reports the same
unsupported syntax and errors as full indexing."""
function walk_extracts(
    plan::WalkPlan,
    @nospecialize(ex),
    @nospecialize(parent_ex),
    argindex
)
    # Function bodies are classified by their parent, whatever their own syntax.
    if parent_ex isa Expr
        parent_head = ex_head(parent_ex)
        if parent_head in (:function, :(->)) && argindex == 2
            signature = ex_args(parent_ex)[1]
            if parent_head == :(->) || !isnothing(anonymous_signature(signature))
                return plan.func || !(ex isa Union{Expr, PLAIN_LEAF})
            end
        end
        if parent_head in (:function, :(=)) &&
           argindex > 1 &&
           has_function_head(ex_args(parent_ex)[1])
            # A named definition's defaults are added with its occurrence.
            return plan.func || plan.default_arguments || !(ex isa Union{Expr, PLAIN_LEAF})
        end
    end
    ex isa Expr || return !(ex isa PLAIN_LEAF)
    head = ex_head(ex)
    args = ex_args(ex)
    if head === :call
        ex_head(parent_ex) in (:function, :do) && return false
        return walk_call_extracts(plan, ex)
    elseif head === :ref
        length(args) == 1 && return plan.zero_index &&
               plan_ref_path(ex, plan.ref, plan.ref_any, plan.ref_names)
        isempty(args) && return true
        return plan_ref_path(ex, plan.ref, plan.ref_any, plan.ref_names)
    elseif head === :(.)
        classify_dot_syntax(ex).kind === :function_value && return false
        length(args) < 2 && return true
        args[2] isa QuoteNode &&
            return plan_ref_path(ex, plan.ref, plan.ref_any, plan.ref_names)
        return plan_ref_path(args[1], plan.call, plan.call_any, plan.call_names)
    elseif head === :(=) || head === Symbol(".=")
        length(args) < 2 && return true
        head === :(=) && has_function_head(args[1]) && return false
        target = args[1]
        target_head = ex_head(target)
        if head === Symbol(".=") ||
           target isa Symbol ||
           target_head in (:(::), :(.), :tuple) ||
           target_head === :ref && !isempty(ex_args(target))
            # A `T{...}` binding name cannot be stored as an assignment name.
            return plan_ref_path(
                target,
                plan.assign,
                plan.assign_any,
                plan.assign_names,
                2,
                true
            )
        end
        return target_head !== :macrocall # other targets are unsupported
    elseif head in UPDATE_ASSIGNMENT_HEADS || head in DOTTED_UPDATE_ASSIGNMENT_HEADS
        return true
    elseif is_dotted_operation(head, args)
        plan.call || return false
        plan.call_any && return true
        name = dotted_operation_name(head, args)
        return !isnothing(name) && name in plan.call_names
    elseif is_undotted_operation(head, args)
        return plan.operations
    elseif head === :function
        length(args) == 1 && args[1] isa Symbol && return false
        isempty(args) && return true
        isnothing(anonymous_signature(args[1])) || return false
        return !has_function_head(args[1])
    elseif head === :do
        length(args) < 2 && return true
        callee = ex_args(args[1])
        isempty(callee) && return true
        # A do block applied to a macro call is that macro call.
        do_target(args[1]) === :macrocall &&
            return !(callee[1] isa Union{Symbol, Expr, GlobalRef})
        return walk_call_extracts(plan, ex)
    elseif head === :for
        safe = length(args) >= 2 && args[1] isa Expr && ex_head(args[1]) in (:(=), :block)
        return plan.loop || !safe
    elseif head === :generator
        return plan.loop || isempty(args)
    elseif head === :module
        o = module_args_offset(args)
        safe =
            length(args) >= 3 + o &&
            args[1+o] isa Bool &&
            args[2+o] isa Symbol &&
            args[3+o] isa Expr
        return plan.mod || !safe
    elseif head === :struct
        safe =
            length(args) >= 3 &&
            args[1] isa Bool &&
            definition_name_ok(args[2]) &&
            args[3] isa Expr
        return plan.strct || !safe
    elseif head === :macro
        signature = length(args) >= 2 ? args[1] : nothing
        safe =
            ex_head(signature) === :call &&
            !isempty(ex_args(signature)) &&
            ex_args(signature)[1] isa Symbol &&
            args[2] isa Expr
        return !safe
    elseif head === :macrocall
        return isempty(args) || !(args[1] isa Union{Symbol, Expr, GlobalRef})
    end
    false
end

# Attribute values as `base_xml` and `to_xml` write them.

"""The value written as `@name`, or `nothing` without that attribute."""
xml_name(@nospecialize(type)) = hasproperty(type, :name) ? type.name : nothing
xml_name(::Union{ForNode, IgnoreNode}) = nothing

"""`name_predicate(pattern)` on the `@name` value `name`."""
function name_matches(pattern, @nospecialize(name))
    isnothing(pattern) && return true
    if pattern isa Symbol
        isnothing(name) && return false
        return name isa Symbol ? name === pattern : string(name) == String(pattern)
    end
    occursin(pattern, isnothing(name) ? "" : string(name))
end

"""The `@ref` value of a reference or assignment, or `nothing`."""
xml_ref(type::Union{ReferenceNode, AssignmentNode, ReferenceAssignmentNode}) =
    is_empty_referer(type.referers) ? nothing :
    referers_to_str(filter(r -> !(r isa Unresolved), type.referers))

"""XPath `normalize-space`: XML whitespace runs become one space, without the ends."""
function xml_normalize_space(text::AbstractString)
    words = split(text, ('\x20', '\t', '\n', '\r'); keepempty = false)
    join(words, " ")
end

"""The `@attr` value, or `nothing` without that attribute."""
function xml_attr(@nospecialize(type))
    hasproperty(type, :attributes) && !isempty(type.attributes) || return nothing
    join(unique(type.attributes), " ")
end

"""The canonical arguments of a definition and the attribute value of each one's type,
as `signature_attributes` writes them."""
function definition_signature(type::FunctionDefinitionNode)
    specs = canonical_arguments(parse_arguments(type.arg_exprs))
    specs, String[signature_type_key(s) for s in specs]
end

"""Argument conditions of execution selectors on the signature attributes. With a
`lookup`, the signature of occurrence `id` is parsed once for every pointcut."""
function arguments_match(args, type::FunctionDefinitionNode, lookup = nothing, id::Int = 0)
    isnothing(args) && return true
    specs, type_keys =
        isnothing(lookup) ? definition_signature(type) :
        get!(() -> definition_signature(type), lookup.signatures, id)
    isnothing(argument_mismatch(args, specs, type_keys))
end

"""The first argument condition that a signature fails, as `(position, field)` with
position 0 for the count, or `nothing` when all hold. Positional conditions apply in
order. Keyword conditions apply to keyword declarations by `keywords_match`; when no
assignment holds, the result is the first keyword condition with field `:keywords`,
and `keyword_failures` gives each failed condition."""
function argument_mismatch(args, specs, type_keys)
    length(specs) == length(args) || return (0, :count)
    general = !keywords_by_position(args)
    for (i, arg) in enumerate(args)
        spec = specs[i]
        spec.kind === arg.kind || return (i, :kind)
        general && arg.kind === :kw && continue
        field = argument_field_mismatch(arg, spec, type_keys[i])
        isnothing(field) || return (i, field)
    end
    general || return nothing
    keywords_match(args, specs, type_keys) && return nothing
    (findfirst(a -> a.kind === :kw, args), :keywords)
end

"""The field in which one condition fails one declaration, or `nothing`."""
argument_field_mismatch(arg, spec, type_key) =
    first_field_mismatch(CONDITION_FIELDS, arg, spec, type_key)

"""The first of `fields` in which `spec` fails condition `arg`, as the field's Symbol,
or `nothing`. A named condition, even one named `Symbol("")`, fails `name` on a
declaration of another name or of none."""
first_field_mismatch(::Tuple{}, arg, spec, type_key) = nothing
first_field_mismatch(fields::Tuple, arg, spec, type_key) =
    field_holds(first(fields), arg, spec, type_key) ?
    first_field_mismatch(Base.tail(fields), arg, spec, type_key) : first(fields).name

"""Whether keyword conditions, all named and with distinct names, apply in name order:
then the one assignment by name is the canonical position."""
function keywords_by_position(args)
    names = Symbol[]
    for arg in args
        arg.kind === :kw || continue
        (isnothing(arg.symbol) || arg.symbol in names) && return false
        push!(names, arg.symbol)
    end
    true
end

"""Whether the keyword condition `arg` may take the keyword declaration `spec`. A named
condition takes a declaration of its name; an unnamed one, a declaration whose name no
keyword condition in `names` gives."""
function keyword_accepts(arg, spec, type_key, names)
    named =
        isnothing(arg.symbol) ? !(spec.symbol in names) :
        isnothing(first_field_mismatch(KEYWORD_NAME_FIELDS, arg, spec, type_key))
    named &&
        isnothing(first_field_mismatch(KEYWORD_FLAG_FIELDS, arg, spec, type_key)) &&
        field_holds(SIGNATURE_FIELDS.type, arg, spec, type_key)
end

"""A maximum matching of keyword conditions to keyword declarations by augmenting
paths. `owner[s]` is the condition index (into `conditions`) that takes declaration
`slots[s]`, or 0; `placed[c]` says whether condition `conditions[c]` takes one."""
function keyword_matching(args, specs, type_keys)
    conditions = findall(a -> a.kind === :kw, args)
    slots = findall(s -> s.kind === :kw, specs)
    names = Symbol[a.symbol for a in args if a.kind === :kw && !isnothing(a.symbol)]
    accepts = [
        keyword_accepts(args[c], specs[s], type_keys[s], names) for
        c in conditions, s in slots
    ]
    owner = zeros(Int, length(slots))
    function augment(c, visited)
        for s in eachindex(slots)
            accepts[c, s] && !visited[s] || continue
            visited[s] = true
            if owner[s] == 0 || augment(owner[s], visited)
                owner[s] = c
                return true
            end
        end
        false
    end
    placed = [augment(c, falses(length(slots))) for c in eachindex(conditions)]
    (; conditions, slots, names, accepts, owner, placed)
end

"""Whether each keyword condition takes a distinct keyword declaration, as a bipartite
matching. Signatures have equal counts and keyword places."""
function keywords_match(args, specs, type_keys)
    count(a -> a.kind === :kw, args) == count(s -> s.kind === :kw, specs) || return false
    names = Set(a.symbol for a in args if a.kind === :kw && !isnothing(a.symbol))
    Key = Tuple{Union{Nothing, Symbol}, Bool, Bool}
    available = Dict{Key, Int}()
    typed = Dict{Tuple{Key, String}, Int}()
    for (i, spec) in enumerate(specs)
        spec.kind === :kw || continue
        name = spec.symbol in names ? spec.symbol : nothing
        key = (name, spec.isvariadic, spec.hasdefault)
        available[key] = get(available, key, 0) + 1
        pair = (key, type_keys[i])
        typed[pair] = get(typed, pair, 0) + 1
    end
    for arg in args
        arg.kind === :kw || continue
        key = map(field -> field.required(arg), KEYWORD_GROUP_FIELDS)
        remaining = get(available, key, 0) - 1
        remaining < 0 && return false
        available[key] = remaining
        type = SIGNATURE_FIELDS.type.required(arg)
        if !isnothing(type)
            pair = (key, type)
            remaining = get(typed, pair, 0) - 1
            remaining < 0 && return false
            typed[pair] = remaining
        end
    end
    true
end

"""Each keyword condition that a maximum matching leaves without a declaration, as
`(position, field, slots, taken)` in condition order, with `slots` the compared keyword
declarations. A named condition is compared with the declaration of its name, or has
field `:name` and no slots without one. An unnamed condition is compared with the
declarations that no condition names: with exactly one, field is where it fails;
otherwise field `:keyword`. A condition that accepts declarations only other conditions
take has field `:keyword`, the first of them as its slot and `taken` the position of the
condition that takes it; `taken` is 0 otherwise."""
function keyword_failures(args, specs, type_keys)
    m = keyword_matching(args, specs, type_keys)
    failures = NamedTuple{
        (:position, :field, :slots, :taken),
        Tuple{Int, Symbol, Vector{Int}, Int}
    }[]
    for (c, i) in enumerate(m.conditions)
        m.placed[c] && continue
        accepted = findfirst(view(m.accepts, c, :))
        if !isnothing(accepted)
            taken = m.conditions[m.owner[accepted]]
            push!(
                failures,
                (; position = i, field = :keyword, slots = [m.slots[accepted]], taken)
            )
            continue
        end
        arg = args[i]
        named = !isnothing(arg.symbol)
        slots =
            named ? filter(s -> specs[s].symbol === arg.symbol, m.slots)[1:min(end, 1)] :
            filter(s -> !(something(specs[s].symbol, Symbol("")) in m.names), m.slots)
        field =
            length(slots) == 1 ?
            argument_field_mismatch(arg, specs[only(slots)], type_keys[only(slots)]) :
            named ? :name : :keyword
        push!(failures, (; position = i, field, slots, taken = 0))
    end
    failures
end

"""The `@name` condition of a named execution selector; without a pattern any name."""
execution_name_matches(pattern, @nospecialize(name)) =
    isnothing(pattern) ? !isnothing(name) : name_matches(pattern, name)

"""The `@type` value of an assignment, or `nothing`."""
assignment_type_key(@nospecialize(type)) = nothing
function assignment_type_key(type::AssignmentNode)
    annotation = type.annotation
    isnothing(annotation) ? nothing : syntax_key(annotation)
end

"""Whether a `@ref` value is an array element (`%[]`) or, otherwise, has a field."""
ref_kind_matches(array::Bool, ref) =
    !isnothing(ref) && (array ? ref == "%[]" : occursin("%.", ref))

"""Whether occurrence `type` satisfies the XPath of built-in pointcut `pc`."""
occurrence_matches(pc::PointcutCallFunction, @nospecialize(type)) =
    type isa FunctionCallNode &&
    name_matches(pc.pattern, type.name) &&
    (isnothing(pc.argc) || static_argc(type) == pc.argc)
occurrence_matches(
    pc::PointcutExecutionFunction,
    @nospecialize(type),
    lookup = nothing,
    id::Int = 0
) =
    type isa FunctionDefinitionNode &&
    execution_name_matches(pc.pattern, type.name) &&
    arguments_match(pc.args, type, lookup, id)
occurrence_matches(
    pc::PointcutExecutionSyntax,
    @nospecialize(type),
    lookup = nothing,
    id::Int = 0
) =
    type isa FunctionDefinitionNode &&
    !isnothing(type.syntax) &&
    type.syntax == pc.syntax &&
    arguments_match(pc.args, type, lookup, id)
occurrence_matches(pc::Pointcut, @nospecialize(type), lookup, id::Int) =
    occurrence_matches(pc, type)
function occurrence_matches(pc::PointcutAssignment, @nospecialize(type))
    type isa Union{AssignmentNode, ReferenceAssignmentNode} || return false
    name_matches(pc.pattern, type.name) || return false
    isnothing(pc.type) && return true
    key = assignment_type_key(type)
    !isnothing(key) && key == syntax_key(pc.type)
end
function occurrence_matches(pc::PointcutAssignmentMutable, @nospecialize(type))
    type isa Union{AssignmentNode, ReferenceAssignmentNode} || return false
    name_matches(pc.pattern, type.name) || return false
    ref_kind_matches(pc.jptype == :ref, xml_ref(type))
end
function occurrence_matches(pc::PointcutSelector, @nospecialize(type))
    if pc.kind == :short_circuit
        type isa OperationNode && !isnothing(type.op) || return false
        return isnothing(pc.parameter) || type.op === pc.parameter
    elseif pc.kind == :chained_comparison
        return type isa OperationNode && isnothing(type.op)
    elseif pc.kind in (:for, :generator)
        type isa (pc.kind == :for ? StdForNode : GeneratorNode) || return false
        return isnothing(pc.parameter) || length(type.ranges) == pc.parameter
    elseif pc.kind == :update_assignment
        type isa ReferenceAssignmentNode || return false
        name_matches(pc.pattern, type.name) || return false
        return isnothing(pc.parameter) || type.op === pc.parameter
    end
    type isa ReferenceNode || return false
    # A read without an index is `ZERO_INDEX_ELEMENT`, which only `index_count = 0` selects.
    zero_index_read(type.full_expr) == reads_zero_index(pc) || return false
    name_matches(pc.pattern, type.name) || return false
    pc.kind == :reference && return true
    ref_kind_matches(pc.kind == :reference_array, xml_ref(type))
end
function occurrence_matches(pc::PointcutDefaultArgument, @nospecialize(type))
    type isa DefaultArgumentNode || return false
    name_matches(pc.owner, type.owner) || return false
    name_matches(pc.parameter, type.name) || return false
    isnothing(pc.keyword) || pc.keyword == type.keyword || return false
    isnothing(pc.position) || pc.position == type.position
end
function occurrence_matches(pc::PointcutObject, @nospecialize(type))
    if pc.pctype == :module
        type isa ModuleNode && name_matches(pc.pattern, type.name) || return false
        return pc.flag == type.isnotbare
    end
    type isa StructNode && name_matches(pc.pattern, type.name) || return false
    pc.flag == type.ismutable
end

"""The nearest enclosing occurrence of `id`, as its XML parent element, or 0."""
occurrence_parent(index, id::Int) = index.parents[id]

function condition_matches(c::NamePrefix, index, id::Int, @nospecialize(type))
    name = xml_name(type)
    !isnothing(name) && startswith(string(name), c.prefix)
end
function condition_matches(c::Tagged, index, id::Int, @nospecialize(type))
    attr = xml_attr(type)
    text = " " * xml_normalize_space(isnothing(attr) ? "" : attr) * " "
    occursin(" " * string(c.tag) * " ", text)
end
"""Whether an occurrence's XML element has `parallel="true"`, as `base_xml` writes it."""
xml_parallel(@nospecialize(type)) = false
xml_parallel(type::FunctionCallNode) = type.isparallel
xml_parallel(type::AssignmentNode) = ex_head(type.full_expr) == Symbol(".=")
xml_parallel(type::ReferenceAssignmentNode) =
    startswith(string(ex_head(type.full_expr)), ".")
condition_matches(c::Broadcasting, index, id::Int, @nospecialize(type)) =
    xml_parallel(type) == c.broadcast
function condition_matches(c::ModulePath, index, id::Int, @nospecialize(type))
    type isa ModuleNode && type.name === last(c.path) || return false
    # Enclosing modules, nearest first, must spell the rest of the path.
    expected = length(c.path) - 1
    found = 0
    parent = occurrence_parent(index, id)
    while parent != 0
        enclosing = index.occurrences.types[parent]
        if enclosing isa ModuleNode
            found += 1
            found > expected && return false
            enclosing.name === c.path[expected-found+1] || return false
        end
        parent = occurrence_parent(index, parent)
    end
    found == expected
end
# The location recorded at the occurrence's arena node, read without its position tuple.
function condition_matches(
    c::Union{InSourceFile, AtSource},
    index,
    id::Int,
    @nospecialize(type)
)
    file, line = occurrence_value(index.locations, id, nothing, (nothing, nothing))
    source_matches(c, file, line)
end
# The declarations that `keyword_records` writes for the XML, compared field by field.
function condition_matches(c::HasKeyword, index, id::Int, @nospecialize(type))
    type isa FunctionDefinitionNode || return false
    required = keyword_record_required(c)
    any(parse_arguments(type.arg_exprs)) do spec
        spec.kind === :kw && keyword_record_holds(required, spec)
    end
end
# The bounds that `where_bound_records` writes for the XML.
function condition_matches(c::HasWhereUpperBound, index, id::Int, @nospecialize(type))
    type isa FunctionDefinitionNode || return false
    any(b -> where_bound_holds(c, b), method_where_upper_bounds(type.full_expr))
end
# The `_ajrefkind` value that `base_xml` writes for a reference read.
condition_matches(c::ReferenceKind, index, id::Int, @nospecialize(type)) =
    type isa ReferenceNode && reference_kind(type.referers) === c.kind
condition_matches(::DynamicCondition, index, id::Int, @nospecialize(type)) = true

"""The nearest strict enclosing occurrence of `id` that is in `ids`, or 0."""
function enclosing_occurrence(index, id::Int, ids)
    parent = occurrence_parent(index, id)
    while parent != 0
        parent in ids && return parent
        parent = occurrence_parent(index, parent)
    end
    0
end

# Per-occurrence flags of one `Within` scope: membership in the scope, and whether a
# strict enclosing occurrence is a member, decided on demand and kept.
const IN_SCOPE = 1
const ENCLOSED = 2
const NOT_ENCLOSED = 4

"""Flags of occurrences `ids` of a scope, by occurrence number, none decided yet; empty
for an empty scope, which encloses nothing."""
function within_flags(parents::Vector{Int}, ids)
    isempty(ids) && return Int[]
    flags = zeros(Int, length(parents))
    for id in ids
        flags[id] = IN_SCOPE
    end
    flags
end

"""The same flags kept only for the occurrences of the scope and those decided, for a
scope and candidates much smaller than the occurrence table."""
function sparse_within_flags(ids)
    flags = Dict{Int, Int}()
    sizehint!(flags, length(ids))
    for id in ids
        flags[id] = IN_SCOPE
    end
    flags
end

const WithinFlags = Union{Vector{Int}, Dict{Int, Int}}

flag_value(flags::Vector{Int}, id::Int) = @inbounds flags[id]
flag_value(flags::Dict{Int, Int}, id::Int) = get(flags, id, 0)
function add_flag!(flags::Vector{Int}, id::Int, flag::Int)
    @inbounds flags[id] |= flag
    nothing
end
function add_flag!(flags::Dict{Int, Int}, id::Int, flag::Int)
    flags[id] = get(flags, id, 0) | flag
    nothing
end

"""Whether a strict enclosing occurrence of `id` is in the scope of `flags`. Each walk
stops at the first enclosing occurrence already decided and decides all it passed, so
the occurrences of one scope are walked once in total."""
function enclosed!(flags::WithinFlags, parents::Vector{Int}, id::Int)
    known = flag_value(flags, id) & (ENCLOSED | NOT_ENCLOSED)
    known == 0 || return known == ENCLOSED
    result = NOT_ENCLOSED
    parent = parents[id]
    while parent != 0
        flag = flag_value(flags, parent)
        if flag & IN_SCOPE != 0
            result = ENCLOSED
            break
        end
        known = flag & (ENCLOSED | NOT_ENCLOSED)
        if known != 0
            result = known
            break
        end
        parent = parents[parent]
    end
    node = id
    while node != parent
        add_flag!(flags, node, result)
        node = parents[node]
    end
    result == ENCLOSED
end

# A table of flags costs a pass over every occurrence; in a table of at least
# `SPARSE_WITHIN_MIN` occurrences, a scope and candidates below its share
# `1 / SPARSE_WITHIN_RATIO` are marked in a `Dict` instead.
const SPARSE_WITHIN_RATIO = 16
const SPARSE_WITHIN_MIN = 1024

"""The flags of a scope of occurrences `ids` for `ncandidates` candidates, in a table
or, for few occurrences in a large table, as marks."""
scope_flags(parents::Vector{Int}, ids, ncandidates::Int)::WithinFlags =
    length(parents) >= SPARSE_WITHIN_MIN &&
    SPARSE_WITHIN_RATIO * (length(ids) + ncandidates) < length(parents) ?
    sparse_within_flags(ids) : within_flags(parents, ids)

"""Flags for `scope`, shared by selections using this walk index, in dense or sparse form."""
function within_flags!(index, scope, ids, ncandidates::Int, queries)::WithinFlags
    get!(index.lookup.within, scope) do
        scope_flags(index.parents, ids, ncandidates)
    end
end

"""Occurrence numbers of one kind by name, each in `index.order`."""
struct NameIndex
    symbols::Dict{Symbol, Vector{Int}}
    # Names that are not Symbols, by display text. Most are never selected, and a Symbol
    # made from their text would stay interned for the rest of the process.
    computed::Dict{String, Vector{Int}}
end

"""Caches of one walk index that selection fills as its pointcuts need them."""
struct SelectionLookup
    # Uncached exact-name selections per occurrence kind; the second builds `names`.
    selections::Dict{Symbol, Int}
    names::Dict{Symbol, NameIndex}
    signatures::Dict{Int, Tuple{Vector{ArgumentSpec}, Vector{String}}}
    within::Dict{Any, WithinFlags}
end

SelectionLookup() = SelectionLookup(
    Dict{Symbol, Int}(),
    Dict{Symbol, NameIndex}(),
    Dict{Int, Tuple{Vector{ArgumentSpec}, Vector{String}}}(),
    Dict{Any, WithinFlags}()
)

"""The occurrence kind that `pc` selects by an exact Symbol name, or `nothing`."""
name_kind(::Pointcut) = nothing
name_kind(pc::PointcutCallFunction) = pc.pattern isa Symbol ? :call : nothing
name_kind(pc::PointcutExecutionFunction) = pc.pattern isa Symbol ? :function : nothing
name_kind(pc::Union{PointcutAssignment, PointcutAssignmentMutable}) =
    pc.pattern isa Symbol ? :assignment : nothing
function name_kind(pc::PointcutSelector)
    pc.pattern isa Symbol || return nothing
    pc.kind in (:for, :generator, :macro_call, :macro_definition) && return nothing
    pc.kind == :update_assignment ? :assignment : :reference
end
name_kind(pc::PointcutObject) =
    pc.pattern isa Symbol ? (pc.pctype == :module ? :module : :struct) : nothing

"""The kind of occurrence `type` for `name_kind`; only that kind can match."""
function occurrence_kind(@nospecialize(type))
    type isa FunctionCallNode && return :call
    type isa FunctionDefinitionNode && return :function
    type isa Union{AssignmentNode, ReferenceAssignmentNode} && return :assignment
    type isa ReferenceNode && return :reference
    type isa ModuleNode && return :module
    type isa StructNode && return :struct
    nothing
end

"""The `NameIndex` of `kind` in `index`, built on first use."""
function name_index!(lookup::SelectionLookup, index, kind::Symbol)
    get!(lookup.names, kind) do
        names = NameIndex(Dict{Symbol, Vector{Int}}(), Dict{String, Vector{Int}}())
        types = index.occurrences.types
        for id in index.order
            type = types[id]
            occurrence_kind(type) === kind || continue
            name = xml_name(type)
            if name isa Symbol
                push!(get!(Vector{Int}, names.symbols, name), id)
            elseif !isnothing(name)
                push!(get!(Vector{Int}, names.computed, string(name)), id)
            end
        end
        names
    end
end

"""Occurrence numbers that may match `pc`, in `index.order`. One exact-name selection
of a kind scans every occurrence; later ones read that kind's name index."""
function candidate_ids(index, pc::Pointcut, lookup)
    kind = name_kind(pc)
    (isnothing(lookup) || isnothing(kind)) && return index.order
    seen = lookup.selections[kind] = get(lookup.selections, kind, 0) + 1
    seen == 1 && return index.order
    names = name_index!(lookup, index, kind)
    symbols = get(names.symbols, pc.pattern, NO_IDS)
    isempty(names.computed) && return symbols
    computed = get(names.computed, String(pc.pattern), NO_IDS)
    isempty(computed) && return symbols
    isempty(symbols) && return computed
    # Both forms of one name occur, which only a scan puts in `index.order`.
    index.order
end

const NO_IDS = Int[]

"""Occurrence numbers selected by `pc` in a walk index, in the XPath result order."""
function selected_ids!(index, pc::Pointcut, queries)
    get!(queries, selection_key(pc)) do
        types = index.occurrences.types
        lookup = get(index, :lookup, nothing)
        Int[
            id for id in candidate_ids(index, pc, lookup) if
            occurrence_matches(pc, types[id], lookup, id)
        ]
    end
end

Base.@nospecializeinfer selected_ids!(index, @nospecialize(pc::KeyedPointcut), queries) =
    selected_ids!(index, pc, queries, selection_key(pc))
# The selection of `pc` under its key `key`; a selector's own key is not read.
selected_ids!(index, pc::Pointcut, queries, key) = selected_ids!(index, pc, queries)

Base.@nospecializeinfer selected_ids!(
    index,
    @nospecialize(pc::CompositePointcut),
    queries,
    key
) = get!(KeyedSelection(merged_ids, index, pc, queries, key), queries, key)
Base.@nospecializeinfer function merged_ids(index, @nospecialize(pc), queries, key)
    left = sorted_selected_ids!(index, getfield(pc, :left), queries, key.left)
    right = sorted_selected_ids!(index, getfield(pc, :right), queries, key.right)
    union = pc isa UnionPointcut
    merge_selection_ids(left, right, union, union, true; sorted = true)
end

function selected_ids!(index, pc::ExceptPointcut, queries, key)
    get!(queries, key) do
        base = sorted_selected_ids!(index, pc.base, queries, key.left)
        exclude = sorted_selected_ids!(index, pc.exclude, queries, key.right)
        merge_selection_ids(base, exclude, true, false, false; sorted = true)
    end
end

"""Numeric-order operands cached separately from the original walk-order results."""
Base.@nospecializeinfer sorted_selected_ids!(
    index,
    @nospecialize(pc::Union{CompositePointcut, ExceptPointcut}),
    queries,
    key
) = selected_ids!(index, pc, queries, key)
function sorted_selected_ids!(index, pc::Pointcut, queries, key)
    get!(queries, (:numeric, key)) do
        ids = selected_ids!(index, pc, queries, key)
        issorted(ids) ? ids : sort(ids)
    end
end

function push_selection_id!(ids::Vector{Int}, id::Int)
    (isempty(ids) || last(ids) != id) && push!(ids, id)
    nothing
end

function merge_selection_ids(
    left::Vector{Int},
    right::Vector{Int},
    keep_left::Bool,
    keep_right::Bool,
    keep_both::Bool;
    sorted::Bool = false
)
    # Built-in selections are ordered. Extension results may not be; cached
    # operands must stay unchanged even when they need sorting or deduplication.
    if !sorted
        left = issorted(left) ? left : sort(left)
        right = issorted(right) ? right : sort(right)
    end
    if !keep_left && !keep_right && keep_both
        small, large = length(left) <= length(right) ? (left, right) : (right, left)
        if length(small) <= length(large) ÷ 4
            result = Int[]
            sizehint!(result, length(small))
            lo = 1
            for id in small
                lo = searchsortedfirst(large, id, lo, length(large), Base.Order.Forward)
                lo > length(large) && break
                large[lo] == id && push_selection_id!(result, id)
            end
            return result
        end
    end
    ids = Int[]
    capacity =
        keep_right ? length(left) + length(right) :
        keep_left ? length(left) : min(length(left), length(right))
    sizehint!(ids, capacity)
    i = j = 1
    while i <= length(left) && j <= length(right)
        a, b = left[i], right[j]
        if a < b
            keep_left && push_selection_id!(ids, a)
            i += 1
        elseif b < a
            keep_right && push_selection_id!(ids, b)
            j += 1
        else
            keep_both && push_selection_id!(ids, a)
            while i <= length(left) && left[i] == a
                i += 1
            end
            while j <= length(right) && right[j] == b
                j += 1
            end
        end
    end
    if keep_left
        for k = i:length(left)
            push_selection_id!(ids, left[k])
        end
    end
    if keep_right
        for k = j:length(right)
            push_selection_id!(ids, right[k])
        end
    end
    ids
end

# The XML route of `Except`; union and intersection are in findpath.jl.
function selected_nodes!(index, pc::ExceptPointcut, queries, key)
    cached_selection!(queries, key) do
        exclude = node_pointers(selected_nodes!(index, pc.exclude, queries, key.right))
        filter(
            node -> !(node.ptr in exclude),
            first(sorted_selected_nodes!(index, pc.base, queries, key.left))
        )
    end
end

function selected_ids!(index, pc::FilteredPointcut, queries, key)
    get!(queries, key) do
        # Every scope is evaluated, even when the candidate set is empty.
        # Each scope's occurrences, replaced by its flags once the candidates are known.
        # A filtered key is `(:filtered, base key, condition keys)`, and the key of
        # `Within(scope)` is `(:within, scope key)`.
        within =
            [(c.scope, last(k)) for (c, k) in zip(pc.conditions, key[3]) if c isa Within]
        scopes =
            WithinFlags[selected_ids!(index, scope, queries, k) for (scope, k) in within]
        candidates = selected_ids!(index, pc.base, queries, key[2])
        # Built-in conditions cannot throw, so an empty scope decides every candidate.
        any(isempty, scopes) && return Int[]
        for (k, (_, scopekey)) in enumerate(within)
            scopes[k] =
                within_flags!(index, scopekey, scopes[k], length(candidates), queries)
        end
        types = index.occurrences.types
        parents = index.parents
        filter(candidates) do id
            type = types[id]
            for c in pc.conditions
                c isa Within && continue
                condition_matches(c, index, id, type) || return false
            end
            all(flags -> enclosed!(flags, parents, id), scopes)
        end
    end
end

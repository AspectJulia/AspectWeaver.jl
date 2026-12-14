export explain_selection

using ..Weaving:
    PointcutCondition,
    DynamicCondition,
    NamePrefix,
    Broadcasting,
    InSourceFile,
    AtSource,
    HasKeyword,
    HasWhereUpperBound,
    ReferenceKind,
    reference_kind,
    method_where_upper_bounds,
    FunctionDefinitionNode,
    parse_arguments,
    keyword_record_required,
    keyword_record_holds,
    UnionPointcut,
    ExceptPointcut,
    PointcutCallFunction,
    PointcutExecutionFunction,
    PointcutExecutionSyntax,
    PointcutAssignment,
    PointcutAssignmentMutable,
    PointcutSelector,
    PointcutObject,
    PointcutDefaultArgument,
    DefaultArgumentNode,
    MacroCallNode,
    MacroDefinitionNode,
    OperationNode,
    OPERATION_KINDS,
    select_occurrences!,
    selection_key,
    to_xpath,
    KeyedPointcut,
    occurrence_id,
    name_matches,
    execution_name_matches,
    static_argc,
    definition_signature,
    argument_mismatch,
    keyword_failures,
    assignment_type_key,
    ref_kind_matches,
    reads_zero_index,
    zero_index_read,
    xml_ref,
    xml_name,
    xml_attr,
    xml_parallel,
    condition_matches,
    enclosing_occurrence,
    occurrence_value,
    source_file_key,
    syntax_key

# The verdict of every pointcut and Within scope is membership in the selector's own
# result for that part, so an explanation cannot disagree with `select_joinpoints`.
# Checks only say why; where they do not reproduce the verdict they are withheld.

"""Selected occurrence ids of a pointcut and the plans of the parts that the explanation
reports: for `|` and `&` the left and right operands, for `Except` the base and the
exclusion, for a filtered pointcut its base and the ids of each `Within` scope
(`nothing` for other conditions). One type holds plans of every depth, so a deeper
pointcut compiles no new explanation method."""
struct ExplainPlan
    pc::Pointcut
    text::String
    ids::Set{Int}
    # A small union, so that reading the parts of a node is not a dynamic call.
    parts::Union{Tuple{}, Tuple{ExplainPlan, ExplainPlan}, Tuple{ExplainPlan, Tuple}}
end

# Selects `pc` under `key`, its part of the key of the explained pointcut, so each part's
# key is built once per explanation; `nothing` for a selector, which builds its own.
explain_ids(index, pc::Pointcut, queries, ::Nothing) =
    Set{Int}(occurrence_id(x) for x in select_occurrences!(index, pc, queries))
explain_ids(index, pc::Pointcut, queries, key) =
    Set{Int}(occurrence_id(x) for x in select_occurrences!(index, pc, queries, key))
function explain_ids(index, pc::Pointcut, queries::SelectionCache, key)
    nodes = select_occurrences!(index, pc, queries, key)
    # A full cache may return a selection without retaining it.
    get(queries.results, key, nothing) === nodes ||
        return Set{Int}(occurrence_id(x) for x in nodes)
    get!(queries.memberships, key) do
        Set{Int}(occurrence_id(x) for x in nodes)
    end
end
explain_ids(index, pc::Pointcut, queries::SelectionCache, ::Nothing) =
    explain_ids(index, pc, queries, (:xpath, to_xpath(pc)))
explain_key(pc::Pointcut) = nothing
explain_key(pc::KeyedPointcut) = selection_key(pc)
explain_key(pc::Pointcut, key) = pc isa KeyedPointcut ? key : nothing

"""Selected occurrence ids of `pc` and of each part that the explanation reports."""
explain_plan(index, pc::Pointcut, queries) =
    explain_plan(index, pc, queries, explain_key(pc))
Base.@nospecializeinfer function explain_plan(
    index,
    @nospecialize(pc::Pointcut),
    queries,
    @nospecialize(key)
)
    ids = explain_ids(index, pc, queries, key)
    ExplainPlan(pc, string(pc), ids, explain_parts(index, pc, queries, key))
end
explain_parts(index, ::Pointcut, queries, key) = ()
Base.@nospecializeinfer function explain_parts(
    index,
    @nospecialize(pc::CompositePointcut),
    queries,
    key
)
    left, right = getfield(pc, :left), getfield(pc, :right)
    (
        explain_plan(index, left, queries, explain_key(left, key.left)),
        explain_plan(index, right, queries, explain_key(right, key.right))
    )
end
function explain_parts(index, pc::ExceptPointcut, queries, key)
    base, exclude = pc.base, pc.exclude
    (
        explain_plan(index, base, queries, explain_key(base, key.left)),
        explain_plan(index, exclude, queries, explain_key(exclude, key.right))
    )
end
# A filtered key is `(:filtered, base key, condition keys)`, and the key of
# `Within(scope)` is `(:within, scope key)`.
Base.@nospecializeinfer function explain_parts(
    index,
    @nospecialize(pc::FilteredPointcut),
    queries,
    key
)
    conditions = getfield(pc, :conditions)
    scopes = ntuple(length(conditions)) do i
        c = conditions[i]
        c isa Within || return nothing
        explain_ids(index, c.scope, queries, explain_key(c.scope, last(key[3][i])))
    end
    base = getfield(pc, :base)
    (explain_plan(index, base, queries, explain_key(base, key[2])), scopes)
end

explain_value(value::Union{Nothing, Bool, Int, String}) = value
explain_value(value) = string(value)

explain_check(check, passed::Bool, expected, actual) = (
    check = check,
    status = passed ? "passed" : "failed",
    expected = explain_value(expected),
    actual = explain_value(actual)
)

explain_name_text(pattern::Symbol) = "== " * String(pattern)
explain_name_text(pattern::String) = "contains " * repr(pattern)

explain_kind(@nospecialize(type), T::Type, expected::String) =
    explain_check("kind", type isa T, expected, string(nameof(typeof(type))))

function explain_name!(checks, pattern, @nospecialize(type))
    isnothing(pattern) && return checks
    name = type.name
    push!(
        checks,
        explain_check(
            "name",
            name_matches(pattern, name),
            explain_name_text(pattern),
            name
        )
    )
end

function explain_arguments!(checks, args, type::FunctionDefinitionNode)
    isnothing(args) && return checks
    specs, type_keys = definition_signature(type)
    mismatch = argument_mismatch(args, specs, type_keys)
    push!(
        checks,
        explain_check(
            "argument_count",
            length(specs) == length(args),
            length(args),
            length(specs)
        )
    )
    length(specs) == length(args) || return checks
    if isnothing(mismatch)
        push!(checks, explain_check("arguments", true, nothing, nothing))
        return checks
    end
    i, field = mismatch
    field === :keywords || return push!(
        checks,
        explain_argument_check(i, field, args[i], specs[i], type_keys[i])
    )
    for failure in keyword_failures(args, specs, type_keys)
        i, field, slots = failure.position, failure.field, failure.slots
        arg = args[i]
        check = if field !== :keyword
            isempty(slots) ?
            explain_check("argument $i $field", false, arg.symbol, nothing) :
            explain_argument_check(
                i,
                field,
                arg,
                specs[only(slots)],
                type_keys[only(slots)]
            )
        else
            declared = join((sprint(show, specs[s]) for s in slots), ", ")
            failure.taken == 0 || (declared *= " taken by argument $(failure.taken)")
            explain_check(
                "argument $i keyword",
                false,
                sprint(show, arg),
                isempty(slots) ? nothing : declared
            )
        end
        push!(checks, check)
    end
    checks
end

"""The failed check of condition `i` in `field` against declaration `spec`."""
function explain_argument_check(i, field, arg, spec, type_key)
    expected, actual =
        field === :kind ? (arg.kind, spec.kind) :
        field === :variadic ? (arg.isvariadic, spec.isvariadic) :
        field === :default ? (arg.hasdefault, spec.hasdefault) :
        field === :name ? (arg.symbol, spec.symbol) : (syntax_key(arg.type), type_key)
    explain_check("argument $i $field", false, expected, actual)
end

"""Checks of a built-in pointcut on one occurrence, or `nothing` without a method."""
explain_checks(::Pointcut, @nospecialize(type)) = nothing

function explain_checks(pc::PointcutCallFunction, @nospecialize(type))
    checks = NamedTuple[explain_kind(type, FunctionCallNode, "FunctionCallNode")]
    type isa FunctionCallNode || return checks
    explain_name!(checks, pc.pattern, type)
    isnothing(pc.argc) && return checks
    argc = static_argc(type)
    push!(checks, explain_check("argc", argc == pc.argc, pc.argc, argc))
end

function explain_checks(pc::PointcutExecutionFunction, @nospecialize(type))
    checks =
        NamedTuple[explain_kind(type, FunctionDefinitionNode, "FunctionDefinitionNode")]
    type isa FunctionDefinitionNode || return checks
    if isnothing(pc.pattern)
        named = execution_name_matches(pc.pattern, type.name)
        push!(checks, explain_check("name", named, "any name", type.name))
    else
        explain_name!(checks, pc.pattern, type)
    end
    explain_arguments!(checks, pc.args, type)
end

function explain_checks(pc::PointcutExecutionSyntax, @nospecialize(type))
    checks =
        NamedTuple[explain_kind(type, FunctionDefinitionNode, "FunctionDefinitionNode")]
    type isa FunctionDefinitionNode || return checks
    syntax = !isnothing(type.syntax) && type.syntax == pc.syntax
    push!(checks, explain_check("syntax", syntax, pc.syntax, type.syntax))
    explain_arguments!(checks, pc.args, type)
end

const ASSIGNMENT_NODE = Union{AssignmentNode, ReferenceAssignmentNode}

function explain_checks(pc::PointcutAssignment, @nospecialize(type))
    checks = NamedTuple[explain_kind(
        type,
        ASSIGNMENT_NODE,
        "AssignmentNode or ReferenceAssignmentNode"
    )]
    type isa ASSIGNMENT_NODE || return checks
    explain_name!(checks, pc.pattern, type)
    isnothing(pc.type) && return checks
    key = assignment_type_key(type)
    expected = syntax_key(pc.type)
    push!(checks, explain_check("type", !isnothing(key) && key == expected, expected, key))
end

explain_ref_text(array::Bool) = array ? "== %[]" : "contains %."

function explain_ref!(checks, array::Bool, @nospecialize(type))
    ref = xml_ref(type)
    push!(
        checks,
        explain_check("ref", ref_kind_matches(array, ref), explain_ref_text(array), ref)
    )
end

function explain_checks(pc::PointcutAssignmentMutable, @nospecialize(type))
    checks = NamedTuple[explain_kind(
        type,
        ASSIGNMENT_NODE,
        "AssignmentNode or ReferenceAssignmentNode"
    )]
    type isa ASSIGNMENT_NODE || return checks
    explain_name!(checks, pc.pattern, type)
    explain_ref!(checks, pc.jptype == :ref, type)
end

function explain_checks(pc::PointcutSelector, @nospecialize(type))
    if pc.kind in OPERATION_KINDS
        checks = NamedTuple[explain_kind(type, OperationNode, "OperationNode")]
        type isa OperationNode || return checks
        actual = isnothing(type.op) ? :chained_comparison : :short_circuit
        push!(checks, explain_check("operation", actual === pc.kind, pc.kind, actual))
        isnothing(pc.parameter) ||
            isnothing(type.op) ||
            push!(
                checks,
                explain_check("op", type.op === pc.parameter, pc.parameter, type.op)
            )
        return checks
    elseif pc.kind in (:macro_call, :macro_definition)
        T, label =
            pc.kind == :macro_call ? (MacroCallNode, "MacroCallNode") :
            (MacroDefinitionNode, "MacroDefinitionNode")
        checks = NamedTuple[explain_kind(type, T, label)]
        type isa T || return checks
        return explain_name!(checks, pc.pattern, type)
    elseif pc.kind in (:for, :generator)
        T, label =
            pc.kind == :for ? (StdForNode, "StdForNode") : (GeneratorNode, "GeneratorNode")
        checks = NamedTuple[explain_kind(type, T, label)]
        type isa T && !isnothing(pc.parameter) || return checks
        iterc = length(type.ranges)
        return push!(
            checks,
            explain_check("iterc", iterc == pc.parameter, pc.parameter, iterc)
        )
    elseif pc.kind == :update_assignment
        checks = NamedTuple[explain_kind(
            type,
            ReferenceAssignmentNode,
            "ReferenceAssignmentNode"
        )]
        type isa ReferenceAssignmentNode || return checks
        explain_name!(checks, pc.pattern, type)
        isnothing(pc.parameter) && return checks
        return push!(
            checks,
            explain_check("op", type.op === pc.parameter, pc.parameter, type.op)
        )
    end
    checks = NamedTuple[explain_kind(type, ReferenceNode, "ReferenceNode")]
    type isa ReferenceNode || return checks
    # A read without an index has `index_count` 0, which only `index_count = 0` selects.
    zero = zero_index_read(type.full_expr)
    if zero || reads_zero_index(pc)
        expected = reads_zero_index(pc) ? 0 : nothing
        actual = zero ? 0 : nothing
        push!(checks, explain_check("index_count", expected === actual, expected, actual))
    end
    explain_name!(checks, pc.pattern, type)
    pc.kind == :reference && return checks
    explain_ref!(checks, pc.kind == :reference_array, type)
end

function explain_checks(pc::PointcutObject, @nospecialize(type))
    T, label, flag, field =
        pc.pctype == :module ? (ModuleNode, "ModuleNode", "notbare", :isnotbare) :
        (StructNode, "StructNode", "mutable", :ismutable)
    checks = NamedTuple[explain_kind(type, T, label)]
    type isa T || return checks
    explain_name!(checks, pc.pattern, type)
    actual = getfield(type, field)
    push!(checks, explain_check(flag, actual == pc.flag, pc.flag, actual))
end

# The owner and the parameter are matched as names are; a nameless argument has
# `nothing`, which only the empty substring matches.
function explain_checks(pc::PointcutDefaultArgument, @nospecialize(type))
    checks = NamedTuple[explain_kind(type, DefaultArgumentNode, "DefaultArgumentNode")]
    type isa DefaultArgumentNode || return checks
    for (check, pattern, actual) in
        (("owner", pc.owner, type.owner), ("parameter", pc.parameter, type.name))
        isnothing(pattern) && continue
        push!(
            checks,
            explain_check(
                check,
                name_matches(pattern, actual),
                explain_name_text(pattern),
                actual
            )
        )
    end
    isnothing(pc.keyword) || push!(
        checks,
        explain_check("keyword", type.keyword == pc.keyword, pc.keyword, type.keyword)
    )
    isnothing(pc.position) || push!(
        checks,
        explain_check("position", type.position == pc.position, pc.position, type.position)
    )
    checks
end

explain_condition_name(c) = string(nameof(typeof(c)))

function explain_condition(c::PointcutCondition, scope, index, id, @nospecialize(type))
    (
        check = explain_condition_name(c),
        status = "unexplained",
        expected = explain_value(c),
        actual = nothing
    )
end
explain_condition(c::DynamicCondition, scope, index, id, @nospecialize(type)) = (
    check = explain_condition_name(c),
    status = "runtime",
    expected = explain_value(c),
    actual = nothing
)
function explain_condition(c::Within, scope, index, id, @nospecialize(type))
    enclosing = enclosing_occurrence(index, id, scope)
    explain_check("Within", enclosing != 0, c.scope, enclosing == 0 ? nothing : enclosing)
end
explain_condition(c::NamePrefix, scope, index, id, @nospecialize(type)) = explain_check(
    "NamePrefix",
    condition_matches(c, index, id, type),
    c.prefix,
    xml_name(type)
)
explain_condition(c::Tagged, scope, index, id, @nospecialize(type)) =
    explain_check("Tagged", condition_matches(c, index, id, type), c.tag, xml_attr(type))
explain_condition(c::Broadcasting, scope, index, id, @nospecialize(type)) = explain_check(
    "Broadcasting",
    condition_matches(c, index, id, type),
    c.broadcast,
    xml_parallel(type)
)
explain_condition(c::ModulePath, scope, index, id, @nospecialize(type)) = explain_check(
    "ModulePath",
    condition_matches(c, index, id, type),
    join(c.path, "."),
    nothing
)

# The recorded file and representative line, read by occurrence number as the selector
# reads them (no position tuple). Unknown or relative files show as `nothing`.
explain_source(index, id) =
    occurrence_value(index.locations, id, nothing, (nothing, nothing))
function explain_source_text(file, line)
    "$(something(file, "nothing")):$(something(line, "nothing"))"
end
explain_lines_text(c::AtSource) =
    c.first_line == c.last_line ? string(c.first_line) : "$(c.first_line)-$(c.last_line)"

function explain_condition(c::InSourceFile, scope, index, id, @nospecialize(type))
    file, _ = explain_source(index, id)
    explain_check(
        "InSourceFile",
        condition_matches(c, index, id, type),
        c.path,
        source_file_key(file)
    )
end
function explain_condition(c::AtSource, scope, index, id, @nospecialize(type))
    file, line = explain_source(index, id)
    explain_check(
        "AtSource",
        condition_matches(c, index, id, type),
        "$(c.path):$(explain_lines_text(c))",
        explain_source_text(source_file_key(file), line)
    )
end

# A keyword as `name; field = value, ...`, in the order the DSL writes the fields.
function explain_keyword_text(name, fields)
    given = ["$key = $(something(value, "nothing"))" for (key, value) in fields]
    isempty(given) ? String(name) : "$(name); $(join(given, ", "))"
end
function explain_keyword_text(c::HasKeyword)
    fields = ((:type, c.type), (:hasdefault, c.hasdefault), (:variadic, c.variadic))
    explain_keyword_text(c.name, filter(f -> !isnothing(last(f)), fields))
end
explain_keyword_text(spec) = explain_keyword_text(
    spec.symbol,
    ((:type, spec.type), (:hasdefault, spec.hasdefault), (:variadic, spec.isvariadic))
)

# The declaration of the keyword that the selector compares: one that holds when there
# is one, else the first of that name, else `nothing` (no such keyword, or not a
# definition).
function explain_condition(c::HasKeyword, scope, index, id, @nospecialize(type))
    declared =
        type isa FunctionDefinitionNode ?
        filter(
            s -> s.kind === :kw && s.symbol === c.name,
            parse_arguments(type.arg_exprs)
        ) : []
    required = keyword_record_required(c)
    i = findfirst(s -> keyword_record_holds(required, s), declared)
    isnothing(i) && !isempty(declared) && (i = 1)
    explain_check(
        "HasKeyword",
        condition_matches(c, index, id, type),
        explain_keyword_text(c),
        isnothing(i) ? nothing : explain_keyword_text(declared[i])
    )
end

# A where bound as `T <: Real`, or `<: Real` for any parameter.
explain_where_bound_text(parameter, bound) =
    isnothing(parameter) ? "<: $bound" : "$parameter <: $bound"

# Every explicit upper bound of the method's own where in source order, as the selector
# reads them, or `nothing` when it writes none (or the occurrence is not a definition).
function explain_condition(c::HasWhereUpperBound, scope, index, id, @nospecialize(type))
    bounds =
        type isa FunctionDefinitionNode ? method_where_upper_bounds(type.full_expr) : []
    explain_check(
        "HasWhereUpperBound",
        condition_matches(c, index, id, type),
        explain_where_bound_text(c.parameter, c.bound),
        isempty(bounds) ? nothing :
        join((explain_where_bound_text(name, bound) for (name, bound) in bounds), ", ")
    )
end

# The kind of the last operation of a reference read, as the selector reads it, or
# `nothing` for another referer or an occurrence that is not a reference read.
function explain_condition(c::ReferenceKind, scope, index, id, @nospecialize(type))
    explain_check(
        "ReferenceKind",
        condition_matches(c, index, id, type),
        c.kind,
        type isa ReferenceNode ? reference_kind(type.referers) : nothing
    )
end

explain_node(plan, form, matched, explained, branch, checks, parts, note) = (
    pointcut = plan.text,
    form = form,
    matched = matched,
    explained = explained,
    branch = branch,
    checks = checks,
    parts = Any[parts...],
    note = note
)

function explain_occurrence(plan, index, id::Int, @nospecialize(type))
    explain_occurrence(plan.pc, plan, index, id, type)
end

function explain_occurrence(pc::Pointcut, plan, index, id, @nospecialize(type))
    matched = id in plan.ids
    checks = explain_checks(pc, type)
    if isnothing(checks)
        note = "This pointcut type has no explanation; matched is the selector's result."
        return explain_node(plan, "custom", matched, false, nothing, NamedTuple[], (), note)
    end
    explained = all(c -> c.status == "passed", checks) == matched
    explained &&
        return explain_node(plan, "leaf", matched, true, nothing, checks, (), nothing)
    note = "The checks do not reproduce the selector for this occurrence; matched is the selector's result."
    explain_node(plan, "leaf", matched, false, nothing, NamedTuple[], (), note)
end

function explain_occurrence(pc::CompositePointcut, plan, index, id, @nospecialize(type))
    matched = id in plan.ids
    left, right = (explain_occurrence(part, index, id, type) for part in plan.parts)
    union = pc isa UnionPointcut
    branch =
        left.matched && right.matched ? "both" :
        left.matched ? "left" : right.matched ? "right" : "none"
    combined = union ? left.matched || right.matched : left.matched && right.matched
    explained = left.explained && right.explained && combined == matched
    explain_node(
        plan,
        union ? "union" : "intersection",
        matched,
        explained,
        branch,
        NamedTuple[],
        (left, right),
        nothing
    )
end

function explain_occurrence(pc::ExceptPointcut, plan, index, id, @nospecialize(type))
    matched = id in plan.ids
    base, exclude = (explain_occurrence(part, index, id, type) for part in plan.parts)
    branch =
        base.matched && exclude.matched ? "both" :
        base.matched ? "left" : exclude.matched ? "right" : "none"
    explained =
        base.explained && exclude.explained && (base.matched && !exclude.matched) == matched
    explain_node(
        plan,
        "except",
        matched,
        explained,
        branch,
        NamedTuple[],
        (base, exclude),
        nothing
    )
end

function explain_occurrence(pc::FilteredPointcut, plan, index, id, @nospecialize(type))
    matched = id in plan.ids
    base_plan, scopes = plan.parts
    base = explain_occurrence(base_plan, index, id, type)
    checks = NamedTuple[
        explain_condition(c, scope, index, id, type) for
        (c, scope) in zip(pc.conditions, scopes)
    ]
    known = all(c -> c.status != "unexplained", checks)
    combined = base.matched && all(c -> c.status in ("passed", "runtime"), checks)
    explained = base.explained && known && combined == matched
    note =
        explained ? nothing :
        known ?
        "The conditions do not reproduce the selector for this occurrence; matched is the selector's result." :
        "A condition has no explanation; matched is the selector's result."
    explained || (checks = filter(c -> c.status == "runtime", checks))
    runtime = matched && any(c -> c.status == "runtime", checks)
    runtime &&
        explained &&
        (note = "Statically selected; runtime conditions are decided at run time.")
    explain_node(plan, "filtered", matched, explained, nothing, checks, (base,), note)
end

function explain_failure(check)
    check.check == "Within" &&
        return "no enclosing occurrence is selected by the Within scope $(check.expected)"
    "$(check.check) expected $(something(check.expected, "nothing")), found $(something(check.actual, "nothing"))"
end

"""One sentence on why a node did not match, from its first failing part."""
function explain_reason(node)
    node.matched && return "selected"
    node.explained ||
        return "not selected; " * something(node.note, "a part cannot be explained.")
    if node.form == "leaf"
        return "not selected: " *
               explain_failure(first(c for c in node.checks if c.status == "failed"))
    elseif node.form == "union"
        return "no branch of the union matched (left: $(explain_reason(node.parts[1])); right: $(explain_reason(node.parts[2])))"
    elseif node.form == "intersection"
        return explain_reason(node.parts[node.parts[1].matched ? 2 : 1])
    elseif node.form == "except"
        base, exclude = node.parts
        base.matched || return explain_reason(base)
        return "not selected: excluded by $(exclude.pointcut)"
    end
    base = only(node.parts)
    base.matched || return explain_reason(base)
    "not selected: " *
    explain_failure(first(c for c in node.checks if c.status == "failed"))
end

"""
    explain_selection(context::InspectionContext, pointcut; occurrence = nothing)

Explain, as plain data, why each occurrence of `context` is or is not selected by
`pointcut`. `occurrence` is an occurrence `id` (or a `JoinPointOccurrence`) from a
selection on the same context; `nothing` explains every occurrence in id order.

A read without an index, a short-circuit or chained comparison and a default value are
occurrences only of an index built for a selector that selects them, and their ids
depend on which of them that selector asks for. A `JoinPointOccurrence` of such an
occurrence is found by its position and kind; when the index of `pointcut` does not
hold it, its row has `selected = false` and `explained = false`. An `id` of such an
occurrence is an `ArgumentError` when the input holds more than one of these three
sorts, because the `id` alone does not say which occurrence is meant.

Each occurrence's `selected` is its membership in `select_joinpoints(context,
pointcut)`, and every reported part's `matched` is membership in the selector's own
result for that part, so the explanation never disagrees with the selector. `checks`
give the name, argument count, argument conditions, the owner, parameter, keyword and
position of a default value (`PC(:default_argument)`), tags, `Within`, the recorded
source file (`InSourceFile`, normalized, `nothing` when unknown or relative), the
recorded `file:line` (`AtSource`, against `path:first-last`), the compared keyword
declaration (`HasKeyword`, `nothing` when none has its name), the explicit upper bounds
of the method's own `where` (`HasWhereUpperBound`, `nothing` when it writes none) and
other conditions with
`status` "passed", "failed", "runtime" (RuntimeIf, RuntimeArgs, RuntimeTarget, CFlow,
decided at run time) or "unexplained". For `|`, `&` and `Except`, `branch` is "left",
"right", "both" or "none"; for `Except` the left part is `base` and the right part
`exclude`. A part whose checks cannot be given, such as a PointcutXPath or an
extension pointcut, has `explained = false` and a `note`; its `matched` still holds.

The result has `schema_version`, `report = "selection_explanation"`, `pointcut`,
`selected_count`, `occurrence_count` and `occurrences`. Each occurrence has the fields
of a `report_data` occurrence and `selected`, `explained`, `reason` and `explanation`.
An explanation part has `pointcut`, `form` ("leaf", "union", "intersection",
"except", "filtered" or "custom"), `matched`, `explained`, `branch`, `checks`,
`parts` and `note`. No generator runs and no program body is evaluated.
"""
function explain_selection(
    context::InspectionContext,
    pointcut::Pointcut;
    occurrence::Union{Nothing, Integer, JoinPointOccurrence} = nothing
)
    index, queries = context_index(context, pointcut)
    plan = explain_plan(index, pointcut, queries)
    selected = select_occurrences!(index, pointcut, queries)
    guarded = Set(guarded_occurrences(index, pointcut, selected, queries))
    count = length(index.occurrences)
    occurrences, indexed = explain_resolved(context, index, occurrence, count, queries)
    types = index.occurrences.types
    rows = map(occurrences) do target
        explanation =
            indexed ? explain_occurrence(plan, index, target.id, types[target.id]) :
            explain_unindexed(plan)
        (;
            report_occurrence(target, indexed ? guarded : NO_GUARDED)...,
            selected = explanation.matched,
            explained = explanation.explained,
            reason = indexed && target.id in guarded ?
                     "selected; runtime conditions are decided at run time" :
                     explain_reason(explanation),
            explanation = explanation
        )
    end
    (;
        report_header("selection_explanation")...,
        generators_ran = false,
        pointcut = plan.text,
        selected_count = length(plan.ids),
        occurrence_count = count,
        occurrences = rows
    )
end

const NO_GUARDED = Set{Int}()

explain_unindexed(plan) = explain_node(
    plan,
    "custom",
    false,
    false,
    nothing,
    NamedTuple[],
    (),
    "This occurrence exists only in an index built for a selector that selects it, and the index of this pointcut does not hold it."
)

"""The occurrences to explain on `index`, and whether `index` holds them. A context's own
occurrences have the same id in every index; an optional occurrence's id depends on the
index, so one taken from another index is found by its place."""
explain_resolved(context, index, ::Nothing, count, queries) =
    explain_targets(index, nothing, count, queries), true

function explain_resolved(context, index, id::Integer, count, queries)
    base = length(getfield(context, :_index).occurrences)
    unknown(n) = ArgumentError("occurrence $id is not an occurrence of this context (1:$n)")
    (id isa Bool || id < 1) && throw(unknown(base))
    id <= base && return explain_targets(index, id, count, queries), true
    every = explain_every_occurrence(context)
    id <= length(every) || throw(unknown(length(every)))
    optional = view(every, (base+1):length(every))
    all(o -> o.expression_type === first(optional).expression_type, optional) || throw(
        ArgumentError(
            "occurrence id $id means different occurrences under different pointcuts of this context; pass the JoinPointOccurrence"
        )
    )
    explain_placed(index, every[Int(id)], base, count, queries, every[Int(id)])
end

function explain_resolved(context, index, occurrence::JoinPointOccurrence, count, queries)
    if 1 <= occurrence.id <= count
        targets = explain_targets(index, occurrence.id, count, queries)
        target = only(targets)
        target.path == occurrence.path &&
            explain_same_place(target, occurrence) &&
            return targets, true
    end
    base = length(getfield(context, :_index).occurrences)
    every = explain_every_occurrence(context)
    found = findfirst(every) do o
        explain_same_place(o, occurrence) &&
            (o.id == occurrence.id || min(o.id, occurrence.id) > base)
    end
    isnothing(found) &&
        throw(ArgumentError("occurrence $(occurrence.id) was not selected on this context"))
    explain_placed(index, every[found], base, count, queries, occurrence)
end

"""Every occurrence of `context` in id order, with all optional occurrences indexed."""
function explain_every_occurrence(context)
    index = context_full_index(context)
    nodes = EzXML.findall("//*[@_ajid]", index.doc)
    sort!(inspection_occurrences(index, nodes); by = o -> o.id, alg = Base.Sort.QuickSort)
end

explain_same_place(a::JoinPointOccurrence, b::JoinPointOccurrence) =
    a.kind == b.kind &&
    a.expression_type == b.expression_type &&
    a.location.position == b.location.position &&
    a.location.file == b.location.file &&
    a.location.line == b.location.line

"""`found`, an occurrence of the fully indexed context, as an occurrence of `index`; when
`index` does not hold it, `shown` as an occurrence it does not hold."""
function explain_placed(index, found, base, count, queries, shown)
    found.id <= base && return explain_targets(index, found.id, count, queries), true
    if count > base
        for target in explain_targets(index, nothing, count, queries)
            target.id > base && explain_same_place(target, found) && return [target], true
        end
    end
    [shown], false
end

function explain_targets(index, ::Nothing, count, queries = nothing)
    nodes = EzXML.findall("//*[@_ajid]", index.doc)
    sort!(inspection_occurrences(index, nodes); by = o -> o.id)
end

function explain_targets(index, id::Integer, count, queries = nothing)
    !(id isa Bool) && 1 <= id <= count || throw(
        ArgumentError("occurrence $id is not an occurrence of this context (1:$count)")
    )
    nodes = if queries isa SelectionCache && queries.capacity != 0
        if isnothing(queries.nodes_by_id)
            queries.nodes_by_id = Dict(
                occurrence_id(node) => node for
                node in EzXML.findall("//*[@_ajid]", index.doc)
            )
        end
        [queries.nodes_by_id[Int(id)]]
    else
        EzXML.findall("//*[@_ajid='$id']", index.doc)
    end
    inspection_occurrences(index, nodes)
end

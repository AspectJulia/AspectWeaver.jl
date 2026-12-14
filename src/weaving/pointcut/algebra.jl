export UnionPointcut, IntersectionPointcut, ExceptPointcut, Except

"""Ordered union of XML joinpoint occurrences; overlapping occurrences are selected once."""
struct UnionPointcut <: Pointcut
    # Abstract fields, as in `ExceptPointcut`: operands are held by reference, so a tree
    # of any depth has this one type and reading an operand copies nothing.
    left::Pointcut
    right::Pointcut
end

"""Intersection by XML occurrence identity, before mapping occurrences to AST positions."""
struct IntersectionPointcut <: Pointcut
    # Abstract fields, as in `ExceptPointcut`: operands are held by reference, so a tree
    # of any depth has this one type and reading an operand copies nothing.
    left::Pointcut
    right::Pointcut
end

"""
    Except(base, exclude)

Occurrences that `base` selects and `exclude` does not, by XML occurrence identity,
in occurrence number order as for `&`. `exclude` must be static: a runtime condition
there would decide at run time whether advice that is already woven applies, which
static selection cannot express. `base` may contain runtime conditions.
"""
struct ExceptPointcut <: Pointcut
    # Abstract fields: every operand pair would otherwise compile its own methods.
    base::Pointcut
    exclude::Pointcut
    function ExceptPointcut(base::Pointcut, exclude::Pointcut)
        contains_dynamic(exclude) && throw(
            ArgumentError(
                "Except exclusions must not contain dynamic conditions; only base may"
            )
        )
        new(base, exclude)
    end
end
const Except = ExceptPointcut

const CompositePointcut = Union{UnionPointcut, IntersectionPointcut}
"""Pointcuts whose selections read their operands' selections. One selection builds the
key of the whole pointcut once (`selection_key`) and passes each operand its part of it,
so the operands' keys are not built again."""
const KeyedPointcut = Union{CompositePointcut, ExceptPointcut, FilteredPointcut}
Base.:|(left::Pointcut, right::Pointcut) = UnionPointcut(left, right)
Base.:&(left::Pointcut, right::Pointcut) = IntersectionPointcut(left, right)

function Base.getproperty(pc::CompositePointcut, name::Symbol)
    name in (:file, :line) && return getproperty(getfield(pc, :left), name)
    getfield(pc, name)
end
Base.propertynames(pc::CompositePointcut, private::Bool = false) =
    (fieldnames(typeof(pc))..., :file, :line)
pointcut_source(pc::CompositePointcut) = pointcut_source(getfield(pc, :left))
function Base.getproperty(pc::ExceptPointcut, name::Symbol)
    name in (:file, :line) && return getproperty(getfield(pc, :base), name)
    getfield(pc, name)
end
Base.propertynames(::ExceptPointcut, private::Bool = false) =
    (fieldnames(ExceptPointcut)..., :file, :line)
pointcut_source(pc::ExceptPointcut) = pointcut_source(getfield(pc, :base))

"""
The query cache key of a union, intersection or difference: its `kind` and the keys of
its operands. A key holds its operands' keys and its hash, so building the key of a
tree visits each node once and hashing a key does not visit its operands. Keys of
equal kinds and equal operand keys are equal, whichever call built them. One type holds
keys of every depth, so a deeper tree compiles no method for its key.
"""
mutable struct SelectionKey
    const kind::Symbol
    const left::Any
    const right::Any
    const hash::UInt
end
SelectionKey(kind::Symbol, @nospecialize(left), @nospecialize(right)) = SelectionKey(
    kind,
    left,
    right,
    hash(right, hash(left, hash(kind, 0x5e1ec7104b3e7a1d % UInt)))
)
Base.hash(key::SelectionKey, h::UInt) = hash(key.hash, h)
Base.isequal(a::SelectionKey, b::SelectionKey) =
    a === b ||
    a.hash == b.hash &&
    a.kind === b.kind &&
    isequal(a.left, b.left) &&
    isequal(a.right, b.right)
Base.:(==)(a::SelectionKey, b::SelectionKey) = isequal(a, b)

# A filtered operand's type names its base's type, so the key methods take composites
# unspecialized and read operands with `getfield`; new trees then compile no new method.
Base.@nospecializeinfer selection_key(@nospecialize(pc::UnionPointcut)) = SelectionKey(
    :union,
    selection_key(getfield(pc, :left)),
    selection_key(getfield(pc, :right))
)
Base.@nospecializeinfer selection_key(@nospecialize(pc::IntersectionPointcut)) =
    SelectionKey(
        :intersection,
        selection_key(getfield(pc, :left)),
        selection_key(getfield(pc, :right))
    )

"""`select(index, pc, queries, key)` as the function that a query cache calls on a miss.
Its fields are abstract, so the selections of composites of every depth share one
method; a closure would be a new type for each type of `pc`."""
struct KeyedSelection <: Function
    select::Function
    index::Any
    pc::Pointcut
    queries::Any
    key::Any
end
(s::KeyedSelection)() = s.select(s.index, s.pc, s.queries, s.key)

module_pointcut(pc::UnionPointcut) = module_pointcut(pc.left) && module_pointcut(pc.right)
module_pointcut(pc::IntersectionPointcut) =
    module_pointcut(pc.left) || module_pointcut(pc.right)
selection_key(pc::ExceptPointcut) =
    SelectionKey(:except, selection_key(pc.base), selection_key(pc.exclude))
module_pointcut(pc::ExceptPointcut) = module_pointcut(pc.base)

# A known bound on possible selected XML families, rather than an assertion that
# an arbitrary XPath has a particular shape. Intersection is a subset of either side.
pointcut_families(::Pointcut) = nothing
pointcut_families(::PointcutAssignment) = Set((:assign,))
pointcut_families(::PointcutAssignmentMutable) = Set((:assign,))
pointcut_families(::PointcutCallFunction) = Set((:call,))
pointcut_families(::Union{PointcutExecutionFunction, PointcutExecutionSyntax}) =
    Set((:function,))
pointcut_families(pc::PointcutObject) = Set((pc.pctype,))
pointcut_families(pc::PointcutSelector) = Set((
    pc.kind == :short_circuit ? :shortcircuit :
    pc.kind == :chained_comparison ? :comparison :
    pc.kind in (:for, :generator) ? :for :
    pc.kind == :update_assignment ? :assign :
    pc.kind == :macro_call ? :macrocall : pc.kind == :macro_definition ? :macro : :ref,
))
pointcut_families(pc::FilteredPointcut) = pointcut_families(pc.base)
function pointcut_families(pc::UnionPointcut)
    left, right = pointcut_families(pc.left), pointcut_families(pc.right)
    isnothing(left) || isnothing(right) ? nothing : union(left, right)
end
function pointcut_families(pc::IntersectionPointcut)
    left, right = pointcut_families(pc.left), pointcut_families(pc.right)
    isnothing(left) ? right : isnothing(right) ? left : intersect(left, right)
end
pointcut_families(pc::ExceptPointcut) = pointcut_families(pc.base)
struct_pointcut(pc::Pointcut) = false
struct_pointcut(pc::PointcutObject) = pc.pctype == :struct
struct_pointcut(pc::FilteredPointcut) = struct_pointcut(pc.base)
struct_pointcut(pc::UnionPointcut) = struct_pointcut(pc.left) && struct_pointcut(pc.right)
struct_pointcut(pc::IntersectionPointcut) =
    struct_pointcut(pc.left) || struct_pointcut(pc.right)
struct_pointcut(pc::ExceptPointcut) = struct_pointcut(pc.base)
contains_composite(::Pointcut) = false
contains_composite(::Union{CompositePointcut, ExceptPointcut}) = true
contains_composite(pc::FilteredPointcut) = contains_composite(pc.base)

function validate(pc::Union{CompositePointcut, ExceptPointcut}, advices::Advices)
    # Operand restrictions intentionally survive intersections that might be empty.
    validate_operand_restrictions(pc, advices)
    if advices.around isa AdviceAround
        families = pointcut_families(pc)
        !isnothing(families) && issubset(families, Set((:call, :function))) || throw(
            ArgumentError(
                "Around composition requires provably call/function-execution selectors"
            )
        )
    end
    true
end

validate_operand_restrictions(pc::Pointcut, advices) = validate(pc, advices)
validate_operand_restrictions(pc::FilteredPointcut, advices) =
    validate_operand_restrictions(pc.base, advices)
function validate_operand_restrictions(pc::CompositePointcut, advices)
    validate_operand_restrictions(pc.left, advices)
    validate_operand_restrictions(pc.right, advices)
    true
end
# Advice never reaches what `exclude` selects, so only `base` restricts it.
validate_operand_restrictions(pc::ExceptPointcut, advices) =
    validate_operand_restrictions(pc.base, advices)

# libxml2 limits parenthesis depth, so nested unions become one flat list of clauses,
# or `nothing` as soon as `render` has no text for an operand.
# Clauses are told apart by their text: objectid of these immutable nodes hashes the
# whole operand tree, recursively, which is what the iteration here avoids.
function union_clauses(render, pc::UnionPointcut)
    pending = Pointcut[getfield(pc, :right), getfield(pc, :left)]
    seen = Set{String}()
    clauses = String[]
    while !isempty(pending)
        operand = pop!(pending)
        if operand isa UnionPointcut
            push!(pending, getfield(operand, :right), getfield(operand, :left))
        else
            clause = render(operand)
            isnothing(clause) && return nothing
            clause in seen || (push!(seen, clause); push!(clauses, clause))
        end
    end
    clauses
end
to_xpath(pc::UnionPointcut) = "(" * join(union_clauses(to_xpath, pc), ") | (") * ")"
# A membership test by count re-evaluates its set at each candidate.
# Only selectors positively known to start from the document are safe there;
# extension selectors may return relative XPath even when they are not PointcutXPath.
const BuiltinSelector = Union{
    PointcutAssignment,
    PointcutAssignmentMutable,
    PointcutCallFunction,
    PointcutExecutionFunction,
    PointcutExecutionSyntax,
    PointcutObject,
    PointcutSelector,
    PointcutDefaultArgument
}
xpath_context_safe(::Pointcut) = false
xpath_context_safe(::BuiltinSelector) = true
xpath_context_safe(pc::CompositePointcut) =
    xpath_context_safe(pc.left) && xpath_context_safe(pc.right)
xpath_context_safe(pc::ExceptPointcut) =
    xpath_context_safe(pc.base) && xpath_context_safe(pc.exclude)
xpath_context_safe(pc::FilteredPointcut) =
    xpath_context_safe(pc.base) && all(condition_context_safe, pc.conditions)
condition_context_safe(::PointcutCondition) = false
condition_context_safe(::BuiltinCondition) = true
condition_context_safe(c::Within) = xpath_context_safe(c.scope)

# A predicate that holds at an element exactly when the document-rooted XPath of `pc`
# selects it, or `nothing` when no such predicate is known. Composites join the
# predicates of their operands, so each operand is written once and the length grows
# linearly with nesting, where a membership test by count writes its set twice.
function xpath_predicate(pc::Pointcut)
    xpath_context_safe(pc) || return nothing
    path = to_xpath(pc)
    "count(. | ($path)) = count(($path))"
end
# Each built-in selector is one `//name[...]` step without positional predicates.
xpath_predicate(pc::BuiltinSelector) = "self::" * chopprefix(to_xpath(pc), "//")
function xpath_predicate(pc::UnionPointcut)
    clauses = union_clauses(xpath_predicate, pc)
    isnothing(clauses) ? nothing : "(" * join(clauses, ") or (") * ")"
end
xpath_predicate(pc::IntersectionPointcut) = join_predicates(" and ", pc.left, pc.right)
function xpath_predicate(pc::ExceptPointcut)
    base = xpath_predicate(pc.base)
    isnothing(base) && return nothing
    exclude = xpath_predicate(pc.exclude)
    isnothing(exclude) ? nothing : "(" * base * ") and not(" * exclude * ")"
end
function xpath_predicate(pc::FilteredPointcut)
    base = xpath_predicate(pc.base)
    isnothing(base) && return nothing
    parts = [base]
    for c in pc.conditions
        predicate = condition_xpath_predicate(c)
        isnothing(predicate) && return nothing
        push!(parts, predicate)
    end
    join(("(" * part * ")" for part in parts), " and ")
end
function join_predicates(operator, left::Pointcut, right::Pointcut)
    lhs = xpath_predicate(left)
    isnothing(lhs) && return nothing
    rhs = xpath_predicate(right)
    isnothing(rhs) ? nothing : "(" * lhs * ")" * operator * "(" * rhs * ")"
end

function to_xpath(pc::IntersectionPointcut)
    predicate = xpath_predicate(pc)
    isnothing(predicate) && throw(
        ArgumentError(
            "XPath string conversion cannot guarantee intersection equivalence for these selectors; weave supports them at the input document"
        )
    )
    "//*[" * predicate * "]"
end

function to_xpath(pc::ExceptPointcut)
    predicate = xpath_predicate(pc)
    isnothing(predicate) && throw(
        ArgumentError(
            "XPath string conversion cannot guarantee difference equivalence for these selectors; weave supports them at the input document"
        )
    )
    "//*[" * predicate * "]"
end

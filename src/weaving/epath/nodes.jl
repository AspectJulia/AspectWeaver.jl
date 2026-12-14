# Node constructors are @nospecialize: one compiled constructor for all argument
# types, since extraction passes many.

"""Syntax that is not a joinpoint; extraction returns the one value `IGNORED`."""
struct IgnoreNode <: ExprType end

const IGNORED = IgnoreNode()

function to_xml(::IgnoreNode)
    EzXML.ElementNode("**ERROR**")
end

"""Set `ref` from the resolved referers; unresolved ones stay in the joinpoint parameter."""
function known_ref_attribute!(n, referers)
    is_empty_referer(referers) || xml_attribute!(
        n,
        "ref",
        referers_to_str(filter(r -> !(r isa Unresolved), referers))
    )
    n
end

abstract type ForNode <: ExprType end

for Node in (:StdForNode, :GeneratorNode)
    @eval struct $Node <: ForNode
        full_expr::Expr
        ranges::Array
        body_expr
        attributes::Array
        function $Node(full_expr, ranges, body_expr, attributes)
            @nospecialize
            new(
                to_nativeexpr(full_expr),
                native_copies(ranges),
                to_nativeexpr(body_expr),
                attributes
            )
        end
    end
end

function base_xml(node::StdForNode)
    n = EzXML.ElementNode("for")
    xml_attribute!(n, "iterc", node.ranges |> length |> string)
    n
end

function base_xml(node::GeneratorNode)
    n = EzXML.ElementNode("for")
    xml_attribute!(n, "iterc", node.ranges |> length |> string)
    xml_attribute!(n, "comprehension", "true")
    n
end

abstract type ObjectExprType <: ExprType end

for (Node, flag, kind, attribute, condition) in (
    (:ModuleNode, :isnotbare, :module, "bare", :(!node.isnotbare)),
    (:StructNode, :ismutable, :struct, "mutable", :(node.ismutable))
)
    @eval begin
        struct $Node <: ObjectExprType
            full_expr::Expr
            name::Symbol
            $flag::Bool
            body_expr::Expr
            attributes::Array
            function $Node(full_expr, name, $flag, body_expr, attributes)
                @nospecialize
                new(
                    to_nativeexpr(full_expr),
                    name,
                    $flag,
                    to_nativeexpr(body_expr),
                    attributes
                )
            end
        end

        function base_xml(node::$Node)
            n = EzXML.ElementNode($(String(kind)))
            xml_attribute!(n, "name", string(node.name))
            if $condition
                xml_attribute!(n, $attribute, "true")
            end
            n
        end

        function to_joinpoint_param(node::$Node)
            JoinPointParamObject(
                node.full_expr,
                node.name,
                $(QuoteNode(kind)),
                node.$flag,
                node.body_expr
            )
        end
    end
end

struct ReferenceNode <: ExprType
    full_expr::Expr
    name::Union{Nothing, Symbol}
    referers::Vector{Referer}
    attributes::Array
    function ReferenceNode(full_expr, name, referers, attributes)
        @nospecialize
        new(to_nativeexpr(full_expr), name, to_nativereferers(referers), attributes)
    end
end

"""The last operation of a reference read, its outermost step: `:index`, `:field`, or
`nothing` for other referers. `ReferenceKind` selects by it."""
function reference_kind(referers)
    isempty(referers) && return nothing
    step = last(referers)
    step isa IndexReferer ? :index : step isa FieldReferer ? :field : nothing
end

function base_xml(node::ReferenceNode)
    n = EzXML.ElementNode(zero_index_read(node.full_expr) ? ZERO_INDEX_ELEMENT : "ref")
    isnothing(node.name) || xml_attribute!(n, "name", string(node.name))
    known_ref_attribute!(n, node.referers)
    kind = reference_kind(node.referers)
    isnothing(kind) || xml_attribute!(n, "_ajrefkind", String(kind))
    n
end

function to_joinpoint_param(node::ReferenceNode)
    JoinPointParamReference(node.full_expr, node.name, node.referers)
end

struct ReferenceAssignmentNode <: ExprType
    full_expr::Expr
    name::Union{Nothing, Symbol}
    referers::Vector{Referer}
    value_expr
    op::Symbol
    attributes::Array
    function ReferenceAssignmentNode(full_expr, name, referers, value_expr, op, attributes)
        @nospecialize
        isnothing(name) &&
            !(ex_head(full_expr) in DOTTED_UPDATE_ASSIGNMENT_HEADS) &&
            !computed_reference(name, referers) &&
            throw(ArgumentError("Unsupported computed target for ordinary assignment"))
        new(
            to_nativeexpr(full_expr),
            name,
            to_nativereferers(referers),
            to_nativeexpr(value_expr),
            op,
            attributes
        )
    end
end

function base_xml(node::ReferenceAssignmentNode)
    n = EzXML.ElementNode("assign")
    startswith(string(ex_head(node.full_expr)), ".") && (n["parallel"] = "true")
    n["op"] = string(node.op)
    isnothing(node.name) || (n["name"] = string(node.name))
    known_ref_attribute!(n, node.referers)
    n
end

function to_joinpoint_param(node::ReferenceAssignmentNode)
    JoinPointParamReferenceAssignment(
        node.full_expr,
        node.name,
        node.referers,
        node.value_expr,
        node.op
    )
end

struct AssignmentNode <: ExprType
    full_expr::Expr
    name::Union{Nothing, Symbol}
    referers::Vector{Referer}
    value_expr
    attributes::Array
    annotation
    function AssignmentNode(
        full_expr,
        name,
        referers,
        value_expr,
        attributes,
        annotation = assignment_annotation(ex_args(full_expr)[1], referers)
    )
        @nospecialize
        isnothing(name) &&
            !(ex_head(full_expr) == Symbol(".=")) &&
            !computed_reference(name, referers) &&
            throw(ArgumentError("Unsupported computed target for ordinary assignment"))
        new(
            to_nativeexpr(full_expr),
            name,
            to_nativereferers(referers),
            to_nativeexpr(value_expr),
            attributes,
            to_nativeexpr(annotation)
        )
    end
end

"""Annotation of this binding occurrence, rather than another tuple target."""
function assignment_annotation(lhs, referers)
    target = lhs
    # parse_ref appends each outer tuple position after its inner positions.
    for ref in Iterators.reverse(referers)
        ref isa DestructuringReferer || continue
        while Meta.isexpr(target, :(::)) && length(ex_args(target)) == 2
            target = ex_args(target)[1]
        end
        Meta.isexpr(target, :tuple) || return nothing
        args = ex_args(target)
        if ref isa PropertyReferer
            # `(; a::T, b)` keeps its properties in its only argument.
            length(args) == 1 && Meta.isexpr(args[1], :parameters) || return nothing
            at = findfirst(p -> property_target(p) === ref.name, ex_args(args[1]))
            isnothing(at) && return nothing
            target = ex_args(args[1])[at]
            continue
        end
        ref.nth <= length(args) || return nothing
        target = args[ref.nth]
        # A slurping target `rest::T...` annotates `rest`.
        ref isa RestReferer && Meta.isexpr(target, :(...)) && (target = ex_args(target)[1])
    end
    Meta.isexpr(target, :(::)) && length(ex_args(target)) == 2 ? ex_args(target)[2] :
    nothing
end

function base_xml(node::AssignmentNode)
    n = EzXML.ElementNode("assign")
    ex_head(node.full_expr) == Symbol(".=") && (n["parallel"] = "true")
    annotation = node.annotation
    isnothing(annotation) || (n["type"] = syntax_key(annotation))
    isnothing(node.name) || (n["name"] = string(node.name))
    known_ref_attribute!(n, node.referers)
    n
end

function to_joinpoint_param(node::AssignmentNode)
    JoinPointParamAssignment(node.full_expr, node.name, node.referers, node.value_expr)
end

struct FunctionDefinitionNode <: ExprType
    full_expr::Expr
    name::NameSyntax
    arg_exprs::Array
    body_expr::Expr
    attributes::Array
    syntax::Union{Nothing, String}
    generated::Any
    function FunctionDefinitionNode(
        full_expr,
        name,
        arg_exprs,
        body_expr,
        attributes,
        syntax = isnothing(name) ?
                 (ex_head(full_expr) == :(->) ? "arrow" : "anonymous-function") : nothing,
        generated = nothing
    )
        @nospecialize
        new(
            to_nativeexpr(full_expr),
            name,
            native_copies(arg_exprs),
            body_expr isa Expr ? to_nativeexpr(body_expr) : Expr(:block, body_expr),
            attributes,
            syntax,
            generated
        )
    end
end

function base_xml(node::FunctionDefinitionNode)
    n = EzXML.ElementNode("function")
    if !isnothing(node.name)
        xml_attribute!(n, "name", string(node.name))
    end
    if !isnothing(node.syntax)
        xml_attribute!(n, "syntax", node.syntax)
    end
    specs = parse_arguments(node.arg_exprs)
    for (name, value) in signature_attributes(specs)
        xml_attribute!(n, name, value)
    end
    # The keyword declarations as `HasKeyword` tests them.
    keywords = keyword_records(specs)
    isnothing(keywords) || xml_attribute!(n, "_ajkeywords", keywords)
    # The explicit upper bounds of the method's own where, as `HasWhereUpperBound` tests.
    bounds = where_bound_records(node.full_expr)
    isnothing(bounds) || xml_attribute!(n, "_ajwherebounds", bounds)
    n
end

function to_joinpoint_param(node::FunctionDefinitionNode)
    JoinPointParamExecutionFunction(
        node.full_expr,
        node.name,
        node.arg_exprs,
        node.body_expr
    )
end

struct FunctionCallNode <: ExprType
    full_expr::Expr
    name::NameSyntax
    referers::Vector{Referer}
    arg_exprs::Array
    isparallel::Bool
    attributes::Array
    function FunctionCallNode(full_expr, name, referers, arg_exprs, isparallel, attributes)
        @nospecialize
        new(
            to_nativeexpr(full_expr),
            to_nativeexpr(name),
            to_nativereferers(referers),
            native_copies(arg_exprs),
            isparallel,
            attributes
        )
    end
end

# Parses every argument in `parse_arguments` order, so a malformed argument after a
# positional splat still throws, but counts as it goes instead of collecting specs.
# The argument vector is passed on so that the loop specializes on its element type.
"""Static positional arity; splats have an unknown runtime length."""
static_argc(node::FunctionCallNode) = count_static_argc(node.arg_exprs)

function count_static_argc(args)
    argc = 0
    variadic = false
    for arg in args
        if Meta.isexpr(arg, :parameters)
            for a in (arg::Expr).args
                call_argument(a, :kw)
            end
        else
            kind, isvariadic = call_argument(arg, :normal)
            kind == :normal || continue
            isvariadic ? (variadic = true) : (argc += 1)
        end
    end
    variadic ? nothing : argc
end

# The kind and variadic flag of call argument `arg`. Branching on the common syntax types
# lets each branch call `parse_argument` statically, so that an untyped element costs no
# dynamic dispatch and the spec is not boxed.
function call_argument(@nospecialize(arg), kind::Symbol)
    spec = if arg isa Symbol
        parse_argument(arg, kind; context = :call)
    elseif arg isa Expr
        parse_argument(arg, kind; context = :call)
    else
        parse_argument(arg, kind; context = :call)
    end
    spec.kind, spec.isvariadic
end

function base_xml(node::FunctionCallNode)
    n = EzXML.ElementNode("call")
    if node.isparallel
        xml_attribute!(n, "parallel", "true")
    end
    if !isnothing(node.name)
        xml_attribute!(n, "name", string(node.name))
    end
    # A computed base has no static name; its known field/index suffix still
    # describes the call. The joinpoint parameter keeps the unresolved AST.
    known_ref_attribute!(n, node.referers)
    argc = static_argc(node)
    isnothing(argc) || xml_attribute!(n, "argc", string(argc))
    n
end

function to_joinpoint_param(node::FunctionCallNode)
    JoinPointParamCallFunction(node.full_expr, node.name, node.referers, node.arg_exprs)
end

struct MacroDefinitionNode <: ExprType
    full_expr::Expr
    name::Symbol
    body_expr::Expr
    attributes::Array
    function MacroDefinitionNode(full_expr, name, body_expr, attributes)
        @nospecialize
        new(to_nativeexpr(full_expr), name, to_nativeexpr(body_expr), attributes)
    end
end

function base_xml(node::MacroDefinitionNode)
    n = EzXML.ElementNode("macro")
    xml_attribute!(n, "name", string(node.name))
    n
end

struct MacroCallNode <: ExprType
    full_expr::Expr
    name::Union{Symbol, Expr, GlobalRef}
    args::Array
    attributes::Array
    function MacroCallNode(full_expr, name, args, attributes)
        @nospecialize
        new(to_nativeexpr(full_expr), name, args, attributes)
    end
end

function base_xml(node::MacroCallNode)
    n = EzXML.ElementNode("macrocall")
    xml_attribute!(n, "name", string(node.name))
    n
end

to_joinpoint_param(node::Union{ForNode, MacroDefinitionNode, MacroCallNode}) =
    JoinPointParamDefault(node.full_expr)

"""A whole undotted short-circuit expression or chained comparison, an occurrence only
of an index built for `PC(:short_circuit)` or `PC(:chained_comparison)`. `op` is the
short-circuit operator, `nothing` for a comparison. The operands stay children of its
element, and the joinpoint keeps the unchanged expression, so they are evaluated as
Julia lowers it."""
struct OperationNode <: ExprType
    full_expr::Expr
    op::Union{Nothing, Symbol}
    attributes::Array
    function OperationNode(full_expr, op, attributes)
        @nospecialize
        new(to_nativeexpr(full_expr), op, attributes)
    end
end

function base_xml(node::OperationNode)
    isnothing(node.op) && return EzXML.ElementNode(COMPARISON_ELEMENT)
    n = EzXML.ElementNode(SHORT_CIRCUIT_ELEMENT)
    xml_attribute!(n, "op", string(node.op))
    n
end

to_joinpoint_param(node::OperationNode) = JoinPointParamOperation(node.full_expr)

"""The default value of argument `name` of the named function `owner`, an occurrence only
of an index built for `PC(:default_argument)`. `expr` is the right-hand side as written,
`keyword` whether the argument is a keyword one, and `position` its place among the
positional, or keyword, declarations. Its position is the right-hand side's, inside the
signature, which no other occurrence has, so the default is evaluated where it is
written."""
struct DefaultArgumentNode <: ExprType
    expr::Any
    owner::String
    name::Union{Nothing, Symbol}
    keyword::Bool
    position::Int
    function DefaultArgumentNode(expr, owner, name, keyword, position)
        @nospecialize
        new(expr isa Expr ? to_nativeexpr(expr) : expr, owner, name, keyword, position)
    end
end

function base_xml(node::DefaultArgumentNode)
    n = EzXML.ElementNode(DEFAULT_ARGUMENT_ELEMENT)
    xml_attribute!(n, "owner", node.owner)
    isnothing(node.name) || xml_attribute!(n, "name", string(node.name))
    xml_attribute!(n, "keyword", string(node.keyword))
    xml_attribute!(n, "position", string(node.position))
    n
end

to_joinpoint_param(node::DefaultArgumentNode) =
    JoinPointParamDefaultArgument(node.expr isa Expr ? node.expr : Expr(:block, node.expr))

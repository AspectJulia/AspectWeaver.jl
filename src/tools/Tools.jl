module Tools

using ..Weaving:
    Aspect,
    Pointcut,
    PC,
    AspConfig,
    Introduction,
    AspectConfiguration,
    AspectBundle,
    WeaveDiagnostic,
    JoinPointLocation,
    DiagnosticContext,
    pre_weave,
    top_statements,
    structure_index,
    selected_nodes!,
    guarded_occurrences,
    xml_display_path,
    unsupported!,
    sanitized_copy,
    copy_input,
    copy_for_result,
    expr_deepcopy,
    syntax_deepcopy_internal,
    validate_introductions,
    inspect_aspects,
    weave,
    EzXML,
    Tagged,
    ModulePath,
    Within,
    condition_predicate,
    CompositePointcut,
    FilteredPointcut,
    FunctionCallNode,
    FunctionDefinitionNode,
    ModuleNode,
    StructNode,
    AssignmentNode,
    ReferenceAssignmentNode,
    ReferenceNode,
    StdForNode,
    GeneratorNode

include("inspection.jl")
include("preview.jl")
include("preview_diff.jl")
include("suggestions.jl")
include("report.jl")
include("explain.jl")
include("compare.jl")

end

export Pointcut, PC

const PC = Pointcut

# Keyword fields of each canonical kind besides `file` and `line`. The factory
# accepts exactly these, and the DSL writer emits them in this order.
const PC_KIND_FIELDS = (;
    :assignment => (:pattern, :type),
    :assignment_array => (:pattern,),
    :assignment_struct => (:pattern,),
    :reference => (:pattern,),
    :reference_array => (:pattern, :index_count),
    :reference_struct => (:pattern,),
    :call_function => (:pattern, :argc),
    :execution_function => (:pattern, :args),
    :execution_do_block => (:args,),
    :execution_arrow => (:args,),
    :execution_anonymous_function => (:args,),
    :module => (:pattern, :notbare),
    :struct => (:pattern, :mutable),
    :update_assignment => (:pattern, :op),
    :for => (:iterc,),
    :generator => (:iterc,),
    :macro_call => (:pattern,),
    :macro_definition => (:pattern,),
    :short_circuit => (:op,),
    :chained_comparison => (),
    :default_argument => (:owner, :parameter, :keyword, :position),
    :xpath => (:xpath,)
)

"""Construct a pointcut from a canonical kind and validated keyword parameters.

Names use Symbol exact matching or String substring matching. `PC(:xpath; xpath=...)`
builds a raw XPath selector. Metadata defaults to file="" and line=0; dedicated
macros capture their invocation's source instead.
"""
function Pointcut(kind::Symbol; parameters...)
    haskey(PC_KIND_FIELDS, kind) || throw(ArgumentError("Unknown pointcut kind: $kind"))
    keys = PC_KIND_FIELDS[kind]
    allowed = (keys..., :file, :line)
    for key in Base.keys(parameters)
        key in allowed ||
            throw(ArgumentError("$kind does not accept $key; allowed parameters: $allowed"))
    end
    file = get(parameters, :file, "")
    line = get(parameters, :line, 0)
    file isa String || throw(ArgumentError("file must be a String"))
    line isa Int && !(line isa Bool) && line >= 0 ||
        throw(ArgumentError("line must be a nonnegative Int"))
    pattern = if :pattern in keys
        value = get(parameters, :pattern, nothing)
        value isa Union{Nothing, Matcher, NamePrefix} || throw(
            ArgumentError("pattern must be a Symbol, String, NamePrefix or nothing")
        )
        value
    else
        nothing
    end
    if pattern isa NamePrefix
        rest = (; (key => value for (key, value) in parameters if key != :pattern)...)
        return Pointcut(kind; rest...) & pattern
    end
    # The execution constructors validate and normalize `args`.
    args = get(parameters, :args, nothing)
    if kind == :xpath
        xpath = get(parameters, :xpath, nothing)
        xpath isa String || throw(ArgumentError("xpath must be a String"))
        return PointcutXPath(xpath, file, line)
    elseif kind == :assignment
        return PointcutAssignment(
            pattern,
            file,
            line;
            type = get(parameters, :type, nothing)
        )
    elseif kind in (:assignment_array, :assignment_struct)
        return PointcutAssignmentMutable(
            pattern,
            kind == :assignment_array ? :ref : :field,
            file,
            line
        )
    elseif kind == :call_function
        argc = get(parameters, :argc, nothing)
        isnothing(argc) ||
            (argc isa Int && !(argc isa Bool) && argc >= 0) ||
            throw(ArgumentError("argc must be a nonnegative Int or nothing"))
        return PointcutCallFunction(pattern, argc, file, line)
    elseif kind == :execution_function
        return PointcutExecutionFunction(pattern, args, file, line)
    elseif kind in (:execution_do_block, :execution_arrow, :execution_anonymous_function)
        syntax =
            kind == :execution_do_block ? "do" :
            kind == :execution_arrow ? "arrow" : "anonymous-function"
        return PointcutExecutionSyntax(syntax, args, file, line)
    elseif kind in (:module, :struct)
        flagkey = kind == :module ? :notbare : :mutable
        flag = get(parameters, flagkey, kind == :module)
        flag isa Bool || throw(ArgumentError("$flagkey must be a Bool"))
        return PointcutObject(pattern, kind, flag, file, line)
    elseif kind == :default_argument
        return PointcutDefaultArgument(
            get(parameters, :owner, nothing),
            get(parameters, :parameter, nothing),
            get(parameters, :keyword, nothing),
            get(parameters, :position, nothing),
            file,
            line
        )
    end
    parameter =
        kind in (:for, :generator) ? get(parameters, :iterc, nothing) :
        kind == :reference_array ? get(parameters, :index_count, nothing) :
        get(parameters, :op, nothing)
    PointcutSelector(kind, pattern, parameter, file, line)
end

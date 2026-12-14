@defparam struct JoinPointExecutionFunction <: JoinPoint
    pointcut::Pointcut
    original_full_expr::Expr
    name::NameSyntax
    original_arg_exprs::Array
    original_body_expr::Expr
end

export JoinPointExecutionFunction

function execution_return_type(full)
    ex_head(full) in (:function, :(=)) || return nothing
    signature = ex_args(full)[1]
    # A tuple signature with a return annotation is rejected by native Julia;
    # do not legalize it by moving its annotation onto our execution frame.
    !has_function_head(signature) && return nothing
    while ex_isexpr(signature, :where)
        signature = ex_args(signature)[1]
    end
    ex_isexpr(signature, :(::)) ? ex_args(signature)[2] : nothing
end

function without_return_type(signature)
    if ex_isexpr(signature, :where)
        args = ex_args(signature)
        Expr(:where, without_return_type(args[1]), args[2:end]...)
    elseif ex_isexpr(signature, :(::))
        ex_args(signature)[1]
    else
        signature
    end
end

"""Static parameter names declared by the `where` clauses of a definition."""
function execution_static_parameters(full)
    names = Symbol[]
    ex_head(full) in (:function, :(=), :(->)) || return names
    signature = ex_args(full)[1]
    while ex_head(signature) in (:(::), :where) && length(ex_args(signature)) >= 2
        args = ex_args(signature)
        if ex_head(signature) == :where
            for p in args[2:end]
                # `T`, `T <: U`, `T >: L` and `L <: T <: U`.
                name =
                    ex_isexpr(p, :comparison) ? ex_args(p)[3] :
                    ex_head(p) in (:<:, :>:) ? ex_args(p)[1] : p
                name isa Symbol && push!(names, name)
            end
        end
        signature = args[1]
    end
    names
end

function execution_symbols!(names, ex)
    if ex isa Symbol
        push!(names, ex)
    elseif ex isa Expr
        foreach(a -> execution_symbols!(names, a), ex.args)
    end
    names
end

execution_binding_head(head) =
    head in (:(=), :(.=), :function, :(->), :let) ||
    head in UPDATE_ASSIGNMENT_HEADS ||
    head in DOTTED_UPDATE_ASSIGNMENT_HEADS

"""Whether `ex` opens a scope, so a `global` declared inside does not reach the code
around it."""
execution_opens_scope(ex) =
    ex.head in (:function, :(->), :macro, :struct, :let, :for, :while, :try, :generator) ||
    ex.head == :(=) && !isempty(ex.args) && has_function_head(ex.args[1])

"""The names one item of a `local` or `global` declaration declares. Julia also accepts
an updating assignment there, as in `global g += 1`."""
execution_declared_names!(names, item) =
    item isa Expr && item.head in UPDATE_ASSIGNMENT_HEADS ?
    call_binding_names!(names, item.args[1]) : call_declared_names!(names, item)

"""The names declared `global` directly in the scope of `ex`."""
function execution_declared_globals!(globals, ex)
    ex isa Expr || return globals
    ex.head == :global && foreach(a -> execution_declared_names!(globals, a), ex.args)
    for a in ex.args
        a isa Expr && (a.head in (:quote, :inert) || execution_opens_scope(a)) && continue
        execution_declared_globals!(globals, a)
    end
    globals
end

"""The names the binding `ex` itself assigns, whatever its head: types, right-hand sides
and indexed or property targets only read names."""
function execution_binding_targets!(names, ex)
    args = ex.args
    if ex.head == :let
        foreach(
            b -> call_binding_names!(names, b),
            Meta.isexpr(args[1], :block) ? args[1].args : (args[1],)
        )
    elseif ex.head == :function && length(args) == 1 && args[1] isa Symbol
        push!(names, args[1])
    elseif ex.head in (:function, :(=))
        call_declared_names!(names, ex)
    elseif ex.head != :(->)
        call_binding_names!(names, args[1])
    end
    names
end

"""Names that `ex` may bind in any scope, over-approximating the locals it declares. A
name declared `global` in its scope or an enclosing one is not a local there, and code
in a quote is not run."""
function execution_bound_symbols!(
    names,
    ex,
    globals = execution_declared_globals!(Set{Symbol}(), ex)
)
    ex isa Expr || return names
    ex.head == :inert && return names
    if ex.head == :quote
        foreach_quote_interpolation(a -> execution_bound_symbols!(names, a, globals), ex)
        return names
    end
    if execution_opens_scope(ex)
        declared = execution_declared_globals!(Set{Symbol}(), ex)
        isempty(declared) || (globals = union(declared, globals))
    end
    if ex.head == :local
        foreach(a -> execution_declared_names!(names, a), ex.args)
    elseif execution_binding_head(ex.head) && !isempty(ex.args)
        for name in execution_binding_targets!(Symbol[], ex)
            name in globals || push!(names, name)
        end
    elseif ex.head == :try && length(ex.args) >= 2 && ex.args[2] isa Symbol
        push!(names, ex.args[2])
    end
    foreach(a -> execution_bound_symbols!(names, a, globals), ex.args)
    names
end

"""Whether an argument declaration destructures a whole argument."""
function execution_destructures(arg)
    Meta.isexpr(arg, :tuple) && return true
    arg isa Expr && arg.head in (:parameters, :kw, :(=), :(...), :(::)) || return false
    ex_isexpr(arg, :(::), 1) && return false
    count = arg.head in (:kw, :(=), :(::)) ? 1 : length(ex_args(arg))
    any(execution_destructures, arg.args[1:count])
end

"""Whether Julia evaluates the return type before destructuring arguments."""
execution_destructures_after_type(param::JoinPointParamExecutionFunction) =
    !isnothing(execution_return_type(param.original_full_expr)) &&
    any(execution_destructures, param.original_arg_exprs)

"""Whether `name` is an all-underscore name, which Julia binds but never lets code read.

Reads the symbol's interned, NUL-terminated name in place instead of building a
`String`; UTF-8 never uses the byte of `'_'` inside another character."""
function write_only_name(name)
    name isa Symbol || return false
    p = Base.unsafe_convert(Ptr{UInt8}, name)
    unsafe_load(p) == 0x00 && return false
    while (b = unsafe_load(p)) != 0x00
        b == UInt8('_') || return false
        p += 1
    end
    true
end

"""Names bound by argument declarations, including destructured elements."""
execution_bindings(arg, names = Symbol[]) = execution_bindings_of((arg,), names)

"""Append to `names` the names the declarations `args` bind and that `names` lacks, each
once in the order first bound."""
function execution_bindings_of(args, names)
    start = length(names) + 1
    for a in args
        push_execution_bindings!(names, a)
    end
    unique_bindings!(names, start)
end

# Pushes every name, repeats included; `unique_bindings!` drops them afterwards.
function push_execution_bindings!(names, arg)
    if arg isa Symbol
        # Write-only names cannot be forwarded.
        write_only_name(arg) || push!(names, arg)
    elseif arg isa Expr
        if arg.head in (:kw, :(=), :(...)) || ex_isexpr(arg, :(::), 2)
            push_execution_bindings!(names, arg.args[1])
        elseif signature_annotation(arg)
            push_execution_bindings!(names, arg.args[3])
        elseif arg.head in (:tuple, :parameters)
            for a in arg.args
                push_execution_bindings!(names, a)
            end
        end
    end
    names
end

# Below this many names a pairwise scan is cheaper than building a set.
const EXECUTION_BINDINGS_SCAN = 128

function binding_among(names, name, last)
    for j = 1:last
        names[j] === name && return true
    end
    false
end

"""Drop from `names[start:end]` the names that occur earlier in `names`."""
function unique_bindings!(names, start)
    n = length(names)
    start > n && return names
    kept = start - 1
    if n <= EXECUTION_BINDINGS_SCAN
        for i = start:n
            name = names[i]::Symbol
            binding_among(names, name, kept) && continue
            names[kept+=1] = name
        end
    else
        seen = sizehint!(Set{Symbol}(), n)
        foreach(j -> push!(seen, names[j]::Symbol), 1:kept)
        for i = start:n
            name = names[i]::Symbol
            name in seen && continue
            push!(seen, name)
            names[kept+=1] = name
        end
    end
    resize!(names, kept)
end

const EXECUTION_META_MACROS =
    Symbol.(["@nospecialize", "@specialize", "@inline", "@noinline"])

function execution_meta_name(ex)
    Meta.isexpr(ex, :macrocall) || return nothing
    ref = macro_reference(ex.args[1], Base, base_core_macro_qualifier)
    isnothing(ref) && return nothing
    owner, name = ref
    # Core defines its own bootstrap versions of all but `@specialize`.
    owner in (Base, Core) || return nothing
    name in EXECUTION_META_MACROS && isdefined(owner, name) ? name : nothing
end

"""Base macros that bind no names besides those written in their arguments."""
const EXECUTION_TRANSPARENT_MACROS = Symbol.([
    "@inbounds",
    "@boundscheck",
    "@inline",
    "@noinline",
    "@nospecialize",
    "@specialize",
    "@assert",
    "@isdefined",
    "@show",
    "@time",
    "@elapsed",
    "@allocated",
    "@debug",
    "@info",
    "@warn",
    "@error",
    "@view",
    "@views",
    "@__dot__",
    "@simd",
    "@static",
    "@label",
    "@goto",
    "@__MODULE__",
    "@__LINE__",
    "@__FILE__",
    "@__DIR__",
    "@NamedTuple",
    "@Kwargs"
])

"""The owner and name of the macro the call `ex` names, or `nothing`."""
function execution_macro_reference(ex)
    macro_reference(ex.args[1], Base, base_core_macro_qualifier)
end

"""Whether the macro call `ex` may bind names not visible in its syntax."""
function execution_opaque_macrocall(ex)
    ref = execution_macro_reference(ex)
    isnothing(ref) && return true
    owner, name = ref
    !(owner in (Base, Core) && name in EXECUTION_TRANSPARENT_MACROS)
end

"""Whether `ex` calls a macro that may bind names not visible in its syntax."""
function execution_opaque_macro(ex)
    ex isa Expr || return false
    ex.head == :macrocall && execution_opaque_macrocall(ex) && return true
    any(execution_opaque_macro, ex.args)
end

"""Body statements that declare properties of the method itself."""
function execution_meta(body)
    statements = Meta.isexpr(body, :block) ? body.args : Any[body]
    filter(statements) do s
        Meta.isexpr(s, :meta) && return true
        name = execution_meta_name(s)
        isnothing(name) && return false
        name in (Symbol("@inline"), Symbol("@noinline")) || return true
        # With an argument these annotate a call or definition, which runs where written.
        all(a -> a isa LineNumberNode, s.args[2:end])
    end
end

"""The setup of one execution joinpoint, built once from its declarations, in the order
Julia runs the method. Its frame (`execution_frame`), argument information, guards and
Around proceeds are built from it.

Public signature: `specs` describe the declarations as the woven method declares them,
in declaration order, and `bindings` are their names: the values an Around proceed may
replace. When advice reads argument information or destructuring must follow the
return type, whole destructured arguments are named (`name_execution_signature`).

Before any advice, as at Julia's function entry: the static parameters (`statics`) and
the declared `return_type` are evaluated, and the arguments destructured. Julia's order
is kept by destructuring before the joinpoint (`preamble`), after evaluating the
return type into `captured_return_type`, unless the type may read a name the body binds
(`return_type_in_body`); the frame then evaluates it in the body's scope, and the
destructuring follows it (`deferred`).

Each proceed: the frame takes `frame_bindings`. With Around these are the bindings and
the receiver of a callable object, which the body may reassign while each proceed must
start from the original binding, and the frame destructures whole arguments again on
current values (`prologue`). Otherwise they are the names the declarations bind.

Body boundary: the frame keeps the method's own `declarations` and gives the original
body its returns, finally blocks and return conversion; a `return` in AST advice ends
its own layer (`execution_return_boundary`), whose result is converted
(`execution_layer_result`). Exit handling: the work before any advice is outside every
layer and monitor, and AfterReturning reads the argument information captured on entry.
"""
struct ExecutionSetup
    specs::Vector{ArgumentSpec}
    bindings::Vector{Any}
    statics::Vector{Symbol}
    return_type::Any
    return_type_in_body::Bool
    captured_return_type::Union{Nothing, Symbol}
    preamble::Vector{Any}
    deferred::Vector{Any}
    frame_bindings::Vector{Any}
    prologue::Vector{Any}
    declarations::Vector{Any}
    specializations::Dict{Symbol, Expr}
end

"""The specialization annotation (`signature_annotation`) of each named declaration in
`specs`, by name, which the frame declares on its parameter of that name."""
function execution_specializations(specs)
    annotations = Dict{Symbol, Expr}()
    for spec in specs
        isnothing(spec.symbol) && continue
        annotation = argument_declaration(
            spec.expression,
            DEFINITION_DEFAULT_HEADS;
            signature = true
        ).specialization
        isnothing(annotation) || (annotations[spec.symbol] = annotation)
    end
    annotations
end

"""The setup of `param` whose declarations are `arguments`, with whole destructured
arguments named and destructured by `destructuring`. By default the signature is kept
as written."""
function execution_setup(
    param::JoinPointParamExecutionFunction,
    arguments = param.original_arg_exprs,
    destructuring = Any[];
    around = false
)
    full = param.original_full_expr
    # Write-only keywords cannot be read, so neither information nor proceeds carry them.
    specs = filter(
        a -> !(a.kind == :kw && write_only_name(a.symbol)),
        parse_arguments(arguments)
    )
    bindings = Any[a.symbol for a in specs]
    if around
        frame_bindings = copy(bindings)
        prologue = destructuring
    else
        frame_bindings = execution_bindings_of(param.original_arg_exprs, Any[])
        prologue = Any[]
    end
    # The receiver is declared by the function name, not among the arguments.
    receiver = callable_receiver(param.name)
    isnothing(receiver) ||
        receiver in frame_bindings ||
        pushfirst!(frame_bindings, receiver)
    return_type = execution_return_type(full)
    in_body = execution_return_type_in_body(param, prologue)
    rejection = execution_return_type_rejection(param, destructuring, in_body)
    isnothing(rejection) || throw(rejection)
    preamble = Any[]
    deferred = Any[]
    captured = nothing
    # Around destructures in each proceed, and without destructuring the entry
    # evaluates the type.
    if !around && !isempty(destructuring)
        if isnothing(return_type)
            append!(preamble, destructuring)
        elseif in_body
            append!(deferred, destructuring)
        else
            captured = gensym(:returntype)
            push!(preamble, Expr(:(=), captured, return_type))
            append!(preamble, destructuring)
        end
    end
    ExecutionSetup(
        specs,
        bindings,
        execution_static_parameters(full),
        return_type,
        in_body,
        captured,
        preamble,
        deferred,
        frame_bindings,
        prologue,
        execution_meta(param.original_body_expr),
        execution_specializations(specs)
    )
end

"""Mark the body of an internal frame (`@inline` and `@propagate_inbounds`), so the
frame is inlined into its caller and its code, including the target call, runs in the
caller's inbounds context instead of always checking bounds."""
inherit_inbounds(body) = Expr(:block, Expr(:meta, :inline, :propagate_inbounds), body)

"""Whether this Julia has `@__FUNCTION__`, whose `Expr(:thisfunction)` gives the
innermost enclosing function (Julia 1.13 and later)."""
const EXECUTION_THISFUNCTION = isdefined(Base, Symbol("@__FUNCTION__"))

"""Whether `ex` may refer to its enclosing function: by `Expr(:thisfunction)`, or by a
macro, such as `@__FUNCTION__`, that may expand to it."""
function execution_self_reference(ex)
    ex isa Expr || return false
    ex.head === :thisfunction && return true
    ex.head === :macrocall && execution_opaque_macro(ex) && return true
    any(execution_self_reference, ex.args)
end

"""Use Julia's function boundary for returns, finally blocks and return conversion.

Argument bindings are passed as frame arguments instead of captured, so a body that
reassigns an argument keeps it unboxed and inferable. The method's own declarations
(`@nospecialize`, `@inline`, ...) stay in the frame and are also returned for the
enclosing method, and the frame inherits that method's inbounds context.

Static parameters are rebound by the frame's own `where` clause instead of captured:
creating a closure reads every captured static parameter, which fails while it is
unbound. The return type is evaluated once, before any advice. When it may read a
name the body binds, it is evaluated in the frame, where Julia gives it the body's
scope: the frame is called once in a mode that returns only the evaluated type.

A body, or a return type evaluated in the frame, that may refer to its own function
(`@__FUNCTION__`) refers to the original function, not the frame: the method's entry
evaluates `Expr(:thisfunction)` and passes it to the frame, whose
`thisfunction-original` declaration, the one Julia gives the body of a method with
keywords, maps the frame's own references to it. Functions and lambdas inside the body
keep their own.

A `return` written in the return type leaves the method: the type-only call then gives
that value instead of the evaluated type (`ExecutionEvaluatedType`).

The frame takes its leading arguments (the mode and given type, the original function,
then the static parameters) before the bindings of `setup`. Returns the work at the
method's entry, the frame definition (`nothing` when the entry contains it), the frame
call, the declarations, and the name of the evaluated return type, if any.
"""
function execution_frame(
    setup::ExecutionSetup,
    target,
    prefix;
    fallthrough = nothing,
    raw = false
)
    return_type = setup.return_type
    if !isnothing(fallthrough)
        # The declared type, as the frame receives it.
        declared =
            isnothing(return_type) ? GlobalRef(Core, :Any) :
            setup.return_type_in_body ? Symbol(prefix, "#given") :
            Symbol(prefix, "#returntype")
        target = execution_fallthrough(target, declared)
    end
    # With AppendBack, a return gives the converted value and a fall-through the value
    # unconverted (`ExecutionExit`).
    tagged(type) =
        isnothing(fallthrough) ? type :
        Expr(:curly, GlobalRef(@__MODULE__, :ExecutionExit), type)
    frame_name = Symbol(prefix, "#execution")
    names = setup.frame_bindings
    in_body_scope = setup.return_type_in_body
    entry = Any[]
    leading = Any[]
    leading_params = Any[]
    where_params = Any[]
    self =
        EXECUTION_THISFUNCTION && (
            execution_self_reference(target) ||
            in_body_scope && execution_self_reference(return_type)
        ) ? Symbol(prefix, "#self") : nothing
    if !isnothing(self)
        push!(entry, Expr(:(=), self, Expr(:thisfunction)))
        push!(leading, self)
        # A function only passed on, as to a keyword call, is otherwise not specialized.
        selftype = Symbol(prefix, "#Self")
        push!(leading_params, Expr(:(::), self, selftype))
        push!(where_params, selftype)
    end
    for (i, name) in enumerate(setup.statics)
        var = Symbol(prefix, "#static", i)
        val = Expr(:curly, GlobalRef(Base, :Val), name)
        push!(entry, Expr(:(=), var, Expr(:if, Expr(:isdefined, name), val, nothing)))
        push!(leading, var)
        push!(
            leading_params,
            Expr(
                :(::),
                var,
                Expr(
                    :curly,
                    GlobalRef(Core, :Union),
                    GlobalRef(Core, :Nothing),
                    Expr(:curly, GlobalRef(Core, :Type), val)
                )
            )
        )
        push!(where_params, name)
    end
    typevar = isnothing(return_type) ? nothing : Symbol(prefix, "#returntype")
    if in_body_scope
        mode = Symbol(prefix, "#typeonly")
        given = Symbol(prefix, "#given")
        evaluated = Symbol(prefix, "#type")
        pushfirst!(where_params, mode)
        pushfirst!(
            leading_params,
            Expr(:(::), Expr(:curly, GlobalRef(Base, :Val), mode)),
            given
        )
        annotation = Expr(
            :if,
            mode,
            Expr(:block, Expr(:(=), evaluated, return_type), GlobalRef(Core, :Any)),
            tagged(given)
        )
        # Argument destructuring in the prologue follows the return type, as in Julia.
        target = Expr(
            :block,
            Expr(
                :&&,
                mode,
                Expr(
                    :return,
                    Expr(:call, GlobalRef(@__MODULE__, :ExecutionEvaluatedType), evaluated)
                )
            ),
            setup.prologue...,
            target
        )
    else
        isempty(setup.prologue) || (target = Expr(:block, setup.prologue..., target))
        if !isnothing(return_type)
            push!(
                entry,
                Expr(:(=), typevar, something(setup.captured_return_type, return_type))
            )
        end
        annotation = isnothing(typevar) ? nothing : tagged(typevar)
    end
    # Destructured names are body locals, unassigned while the type is evaluated.
    destructured =
        execution_bindings_of((s.args[1].args[1] for s in setup.deferred), Symbol[])
    renamed = Dict(n => Symbol(prefix, "#", n) for n in destructured)
    if !isempty(renamed)
        rebinding = [Expr(:local, Expr(:(=), n, renamed[n])) for n in destructured]
        target = Expr(:block, target.args[1], rebinding..., target.args[2:end]...)
    end
    # A frame parameter specializes as the declaration it takes does.
    frame_params = Any[get(renamed, n, n) for n in names]
    for (i, n) in enumerate(names)
        haskey(renamed, n) && continue
        specialization = get(setup.specializations, n, nothing)
        isnothing(specialization) && continue
        frame_params[i] =
            Expr(:macrocall, deepcopy(specialization.args[1]), specialization.args[2], n)
    end
    signature = Expr(:call, frame_name, leading_params..., frame_params...)
    isnothing(annotation) || (signature = Expr(:(::), signature, annotation))
    isempty(where_params) || (signature = Expr(:where, signature, where_params...))
    noinline = any(d -> execution_meta_name(d) == Symbol("@noinline"), setup.declarations)
    noinline || (target = inherit_inbounds(target))
    isnothing(self) ||
        (target = Expr(:block, Expr(:meta, Symbol("thisfunction-original"), self), target))
    definition = Expr(:function, signature, target)
    mode_argument(typeonly) = Expr(:call, Expr(:curly, GlobalRef(Base, :Val), typeonly))
    # Julia lowering resolves a `where` parameter of a closure nested in another
    # closure to the enclosing method's static parameter of the same name.
    hoisted = in_body_scope || !isempty(setup.statics)
    hoisted && push!(entry, definition)
    call = if in_body_scope
        outcome = Symbol(prefix, "#typeoutcome")
        push!(
            entry,
            Expr(
                :(=),
                outcome,
                Expr(
                    :call,
                    frame_name,
                    mode_argument(true),
                    nothing,
                    leading...,
                    [haskey(renamed, n) ? nothing : n for n in names]...
                )
            ),
            Expr(
                :||,
                Expr(
                    :call,
                    GlobalRef(Core, :isa),
                    outcome,
                    GlobalRef(@__MODULE__, :ExecutionEvaluatedType)
                ),
                Expr(:return, outcome)
            ),
            Expr(:(=), typevar, Expr(:., outcome, QuoteNode(:type)))
        )
        append!(entry, setup.deferred)
        Expr(:call, frame_name, mode_argument(false), typevar, leading..., names...)
    else
        Expr(:call, frame_name, leading..., names...)
    end
    hoisted && (definition = nothing)
    if !isnothing(fallthrough)
        # How the frame ended (`execution_exit_state`); normal until it is called.
        pushfirst!(
            entry,
            Expr(
                :(=),
                fallthrough,
                Expr(
                    :call,
                    Expr(:curly, GlobalRef(Base, :RefValue), GlobalRef(Core, :UInt8)),
                    EXECUTION_NORMAL
                )
            )
        )
        exit = Symbol(prefix, "#exit")
        value = raw || isnothing(typevar) ? Any[exit] : Any[exit, typevar]
        state = Expr(:call, GlobalRef(@__MODULE__, :execution_exit_state), exit, raw)
        # A `let` keeps each copy of the call (a guarded Rewrite copies it) local.
        call = Expr(
            :let,
            Expr(:(=), exit, call),
            Expr(
                :block,
                Expr(:call, GlobalRef(Base, :setindex!), fallthrough, state),
                Expr(:call, GlobalRef(@__MODULE__, :execution_exit_value), value...)
            )
        )
    end
    (;
        entry,
        definition,
        call,
        declarations = deepcopy.(setup.declarations),
        return_type = typevar
    )
end

"""The result of a frame call that evaluated the return type. Any other result is the
value of a `return` written in the type, which leaves the method."""
struct ExecutionEvaluatedType{T}
    type::T
end
# Keeps the evaluated type known to inference.
ExecutionEvaluatedType(type::Type{T}) where {T} = ExecutionEvaluatedType{Type{T}}(type)

"""Whether `ex` is a label, which Julia allows only as a statement."""
function execution_label(ex)
    Meta.isexpr(ex, :symboliclabel) && return true
    Meta.isexpr(ex, :macrocall) || return false
    ref = macro_reference(ex.args[1], Base, base_core_macro_qualifier)
    !isnothing(ref) && first(ref) in (Base, Core) && last(ref) === Symbol("@label")
end

"""How an execution frame with AppendBack ended, for a declared return type `T`: by a
`return`, whose value Julia converts to `T` as it returns (`ExecutionReturned`), or by
its last statement, whose value the AppendBack code replaces (`ExecutionFell`)."""
abstract type ExecutionExit{T} end
struct ExecutionReturned{T} <: ExecutionExit{T}
    value::T
end
struct ExecutionFell{T, V} <: ExecutionExit{T}
    value::V
end
ExecutionFell{T}(value::V) where {T, V} = ExecutionFell{T, V}(value)
# Julia converts a returned value not of type `T` with this, as a native return does.
Base.convert(::Type{ExecutionExit{T}}, value) where {T} =
    ExecutionReturned{T}(value isa T ? value : convert(T, value)::T)

# How the inner code of an execution layer ended: by a `return` of the original body, so
# AppendBack code does not run; normally; or by the end of the original body, with its
# value unconverted because AppendBack code replaces it (`raw`). The generated state
# starts at `EXECUTION_NORMAL` on entry. Each frame call (each `proceed`) sets it with
# `execution_exit_state`; the code of a layer and the value of an Around or Rewrite layer
# set it back to `EXECUTION_NORMAL`, and `execution_settled` converts a raw value and sets
# `EXECUTION_NORMAL`. AppendBack code reads it right after its own proceed, so the state
# describes the frame call it made (`formal/tla/CompletionMonitor.tla`).
const EXECUTION_RETURNED = 0x00
const EXECUTION_NORMAL = 0x01
const EXECUTION_RAW = 0x02
execution_exit_state(exit, raw::Bool) =
    exit isa ExecutionFell ? (raw ? EXECUTION_RAW : EXECUTION_NORMAL) : EXECUTION_RETURNED
execution_exit_value(exit::ExecutionExit) = exit.value
execution_exit_value(value) = value
# The value at the end of the original body, converted as Julia converts it on return.
function execution_exit_value(exit, type)
    exit isa ExecutionFell || return execution_exit_value(exit)
    value = exit.value
    value isa type ? value : convert(type, value)::type
end

"""The original body `body`, ending by its last statement with that value as
`ExecutionFell{declared}`. Execution AppendBack code runs only after such an end, as
code after the body in one native block does. The scope of the last statement and the
declarations before it are kept."""
# A block keeps a captured assignment from becoming a chained assignment, whose
# RHS Julia evaluates before the original assignment's left-hand side.
capture_value(result, ex) =
    Expr(:(=), result, Meta.isexpr(ex, :(=)) ? Expr(:block, ex) : generated_value_tail(ex))

function execution_fallthrough(body, declared)
    fell(value) =
        Expr(:call, Expr(:curly, GlobalRef(@__MODULE__, :ExecutionFell), declared), value)
    statements = Meta.isexpr(body, :block) ? copy(body.args) : Any[body]
    i = findlast(s -> !(s isa LineNumberNode), statements)
    if isnothing(i)
        push!(statements, fell(nothing))
    elseif Meta.isexpr(statements[i], :return)
        # The body cannot end after it.
    elseif Meta.isexpr(statements[i], :block)
        statements[i] = execution_fallthrough(statements[i], declared)
    elseif execution_label(statements[i]) ||
           Meta.isexpr(statements[i], :meta) ||
           !isempty(execution_meta(statements[i]))
        # A label or declaration is only a statement; its value is `nothing`.
        insert!(statements, i + 1, fell(nothing))
    else
        value = gensym(:value)
        statements[i] = capture_value(value, statements[i])
        insert!(statements, i + 1, fell(value))
    end
    Expr(:block, statements...)
end

"""The result of one execution layer whose around code is `target`, converted to the
declared return type before the layer's exit advice, as a native return would be: a
value of the declared type is kept."""
function execution_layer_result(frame, target, prefix; state = nothing)
    isnothing(frame.return_type) && return target
    result = gensym(prefix)
    kept = Expr(:call, GlobalRef(Core, :isa), result, frame.return_type)
    # An unconverted end of the original body is not a return.
    isnothing(state) || (
        kept = Expr(
            :||,
            kept,
            Expr(
                :call,
                GlobalRef(Core, :(===)),
                Expr(:call, GlobalRef(Base, :getindex), state),
                EXECUTION_RAW
            )
        )
    )
    Expr(
        :block,
        Expr(:(=), result, target),
        Expr(
            :if,
            kept,
            result,
            Expr(
                :(::),
                Expr(:call, GlobalRef(Base, :convert), frame.return_type, result),
                frame.return_type
            )
        )
    )
end

"""A function boundary for AST advice code that may `return`: the `return` ends this
layer's code, as the original body's own return does, so its value is this layer's
result and return conversion and exit advice still see it. The boundary inherits the
method's inbounds context, as the frame does."""
execution_return_boundary(code) =
    Expr(:call, Expr(:->, Expr(:tuple), inherit_inbounds(code)))

function execution_has_closure(ex, depth::Int = 0)
    ex isa Expr || return false
    ex.head === :inert && return false
    depth == 0 &&
        (
            ex.head in (:function, :(->), :generator, :opaque_closure) ||
            ex.head === :(=) && !isempty(ex.args) && has_function_head(ex.args[1])
        ) &&
        return true
    inner = ex.head === :quote ? depth + 1 : ex.head === :$ && depth > 0 ? depth - 1 : depth
    any(a -> execution_has_closure(a, inner), ex.args)
end

"""Whether evaluating `ex` runs a macro that may expand to a closure not visible in its
syntax. `@__FUNCTION__` expands to a function reference, not a closure."""
function execution_hides_closure(ex, depth::Int = 0)
    ex isa Expr || return false
    ex.head === :inert && return false
    if depth == 0 && ex.head === :macrocall && execution_opaque_macrocall(ex)
        ref = execution_macro_reference(ex)
        (isnothing(ref) || last(ref) !== Symbol("@__FUNCTION__")) && return true
    end
    inner = ex.head === :quote ? depth + 1 : ex.head === :$ && depth > 0 ? depth - 1 : depth
    any(a -> execution_hides_closure(a, inner), ex.args)
end

"""The binding a closure in the return type may capture and the body initializes or
reassigns, as text for the rejection, or `nothing`."""
function execution_return_type_capture(param::JoinPointParamExecutionFunction, prologue)
    return_type = execution_return_type(param.original_full_expr)
    hidden = execution_hides_closure(return_type)
    hidden || execution_has_closure(return_type) || return nothing
    arguments = execution_bindings_of(param.original_arg_exprs, Symbol[])
    body = Expr(:block, prologue..., param.original_body_expr)
    owners = call_scope_analysis(Expr(:function, Expr(:tuple, arguments...), body))
    owner = owners[body]
    candidates = setdiff(
        owner.locals,
        arguments,
        execution_static_parameters(param.original_full_expr)
    )
    # Assignment in a nested closure can also update the method's argument slot;
    # field and array mutation do not rebind that slot.
    for scope in values(owners), name in scope.candidates
        name in arguments &&
            call_binding_owner(scope, name) === owner &&
            push!(candidates, name)
    end
    body_macro = execution_opaque_macro(param.original_body_expr)
    body_macro && union!(candidates, generated_names(return_type).free)
    named(names) = "`$(first(sort!(collect(names); by = string)))`"
    # Neither the closure nor what it captures can be seen.
    hidden && return isempty(candidates) ? (body_macro ? "a name a macro binds" : nothing) :
           named(candidates)
    isempty(candidates) && return nothing
    # The lexical analyzer identifies a closure's scope through its body Expr;
    # normalize bare generated bodies without expanding or evaluating macros.
    blocked(ex) = ex isa Expr ? block_function_body!(rebuild_expr_args(blocked, ex)) : ex
    probe = Expr(:block, blocked(return_type))
    scope = call_scope_analysis(Expr(:function, Expr(:tuple, candidates...), probe))[probe]
    captured = scope.captured
    # Opaque constructs and generator scopes cannot establish capture freedom.
    scope.unsafe &&
        union!(captured, intersect(candidates, generated_names(return_type).free))
    isempty(captured) ? nothing : named(captured)
end

"""Why the declared return type of `param` cannot be woven, or `nothing`. `in_body` is
`execution_return_type_in_body`, and `destructuring` the destructuring of whole arguments."""
function execution_return_type_rejection(
    param::JoinPointParamExecutionFunction,
    destructuring,
    in_body
)
    return_type = execution_return_type(param.original_full_expr)
    isnothing(return_type) && return nothing
    capture = execution_return_type_capture(param, destructuring)
    isnothing(capture) || return ArgumentError(
        "Execution advice cannot weave return type `$return_type`: a closure may capture $capture, " *
        "whose binding is initialized or reassigned in the body; the return type and body use separate execution frames"
    )
    # The frame evaluates the type only once, so names it binds would be unbound in the
    # body when the frame is entered again for the call.
    in_body &&
        !isempty(execution_bound_symbols!(Set{Symbol}(), return_type)) &&
        return ArgumentError(
            "Execution advice cannot weave return type `$return_type`: it binds names and reads a name bound in the body"
        )
    nothing
end

"""What `execution_setup` would reject for `param`, or `nothing`, decided before any
Advice is generated so the hit can be reported as unsupported. Destructuring follows the
return type whether or not advice reads the arguments, so only `around` matters."""
function execution_return_type_unsupported(
    param::JoinPointParamExecutionFunction;
    around = false
)
    isnothing(execution_return_type(param.original_full_expr)) && return nothing
    destructuring = Any[]
    execution_destructures_after_type(param) &&
        foreach(a -> name_execution_argument(a, destructuring), param.original_arg_exprs)
    prologue = around ? destructuring : Any[]
    execution_return_type_rejection(
        param,
        destructuring,
        execution_return_type_in_body(param, prologue)
    )
end

"""Whether the return type may read a name that the body binds as its own local.

Julia evaluates the return type in the body's scope. Arguments and static parameters
are bound before both, so evaluating the type outside the body differs only for the
other names bound in the body, or in a `prologue` that destructures arguments there.
A macro in the body may bind any name, so the type is then assumed to read one,
unless it binds names itself and so cannot be evaluated in the frame.
"""
function execution_return_type_in_body(param::JoinPointParamExecutionFunction, prologue)
    full = param.original_full_expr
    return_type = execution_return_type(full)
    isnothing(return_type) && return false
    bound = execution_bound_symbols!(Set{Symbol}(), param.original_body_expr)
    setdiff!(bound, execution_static_parameters(full))
    foreach(a -> setdiff!(bound, execution_bindings(a)), param.original_arg_exprs)
    foreach(p -> execution_bound_symbols!(bound, p), prologue)
    !isdisjoint(execution_symbols!(Set{Symbol}(), return_type), bound) && return true
    execution_opaque_macro(param.original_body_expr) &&
        isempty(execution_bound_symbols!(Set{Symbol}(), return_type))
end

need_preresolveargs(::JoinPointParamExecutionFunction) = true

"""Capture whole destructured arguments, leaving types and defaults untouched."""
function name_execution_argument(arg, destructuring = Any[])
    if Meta.isexpr(arg, :tuple)
        # Tuple and property destructuring, `(a, b)` and `(; a, b)`, share this path.
        name = gensym(:argument)
        # Argument bindings shadow enclosing locals; a plain assignment would
        # capture them when this method is defined inside another function.
        push!(destructuring, Expr(:local, Expr(:(=), arg, name)))
        name
    elseif write_only_name(arg)
        # Write-only names cannot be read into argument information.
        gensym(:argument)
    elseif signature_annotation(arg)
        inner = arg.args[3]
        # Julia rejects a destructuring tuple here, so the definition is kept to fail
        # as it does natively. An anonymous `::T` is named without the annotation,
        # which Julia does not apply to an unnamed argument.
        Meta.isexpr(inner, :tuple) && return arg
        ex_isexpr(inner, :(::), 1) && return name_execution_argument(inner, destructuring)
        ex_rebuild(
            arg,
            :macrocall,
            arg.args[1],
            arg.args[2],
            name_execution_argument(inner, destructuring)
        )
    elseif Meta.isexpr(arg, :parameters)
        # A keyword name is public: a write-only keyword keeps its name and is left
        # out of argument information instead.
        Expr(
            :parameters,
            [
                write_only_keyword(a) ? a : name_execution_argument(a, destructuring) for
                a in arg.args
            ]...
        )
    elseif ex_isexpr(arg, :(::), 1)
        ex_rebuild(arg, :(::), gensym(:argument), arg.args[1])
    elseif arg isa Expr && arg.head in (:kw, :(=), :(...), :(::))
        # Defaults and type annotations are expressions, not declarations.
        count = arg.head == :(...) ? length(arg.args) : 1
        Expr(
            arg.head,
            [
                i <= count ? name_execution_argument(a, destructuring) : a for
                (i, a) in enumerate(arg.args)
            ]...
        )
    else
        arg
    end
end

"""Whether a keyword declaration binds a write-only name."""
write_only_keyword(arg) = write_only_name(parse_argument(arg, :kw).symbol)

"""Whether this Julia rejects a method with keywords and a write-only positional name."""
const WRITE_ONLY_POSITIONAL_WITH_KEYWORDS_REJECTED =
    Meta.isexpr(Meta.lower(@__MODULE__, :((_; k) -> nothing)), :error)

"""The name declared by a positional argument, or `nothing` for an unnamed or
destructured one."""
function positional_declared_name(arg)
    if arg isa Symbol
        arg
    elseif arg isa Expr && (arg.head in (:kw, :(=), :(...)) || ex_isexpr(arg, :(::), 2))
        positional_declared_name(arg.args[1])
    elseif signature_annotation(arg)
        positional_declared_name(arg.args[3])
    end
end

"""Name the arguments of a signature, keeping write-only positional names where Julia
rejects them beside keywords so the definition fails as it does natively. In a block,
`(x; k)`, the first argument is positional and the others are keywords."""
function name_execution_arguments(args, destructuring; block = false)
    keep =
        WRITE_ONLY_POSITIONAL_WITH_KEYWORDS_REJECTED && if block
            count(a -> !(a isa LineNumberNode), args) > 1
        else
            any(a -> Meta.isexpr(a, :parameters) && !isempty(a.args), args)
        end
    Any[
        if a isa LineNumberNode ||
           keep &&
           !Meta.isexpr(a, :parameters) &&
           write_only_name(positional_declared_name(a))
            a
        else
            name_execution_argument(a, destructuring)
        end for a in args
    ]
end

function name_execution_signature(signature, destructuring = Any[]; arrow = false)
    # A one-operand `::T` is an unnamed argument, not a signature wrapper. An arrow has
    # no return type, so its `::` around a tuple declares one destructured argument.
    if Meta.isexpr(signature, :where) ||
       ex_isexpr(signature, :(::), 2) && !(arrow && Meta.isexpr(signature.args[1], :tuple))
        Expr(
            signature.head,
            name_execution_signature(signature.args[1], destructuring; arrow),
            signature.args[2:end]...
        )
    elseif Meta.isexpr(signature, :call)
        Expr(
            :call,
            signature.args[1],
            name_execution_arguments(signature.args[2:end], destructuring)...
        )
    elseif signature isa Expr && signature.head in (:tuple, :block)
        Expr(
            signature.head,
            name_execution_arguments(
                signature.args,
                destructuring;
                block = signature.head == :block
            )...
        )
    else
        name_execution_argument(signature, destructuring)
    end
end

function require_named_execution_arguments(specs)
    all(a -> !isnothing(a.symbol), specs) || throw(
        ArgumentError(
            "WithArgs and Around execution advice require named or tuple-destructured arguments"
        )
    )
    specs
end

"""Parse named WithArgs execution arguments, rejecting unnamed ones as `preresolve` does."""
execution_withargs_arguments(arguments) =
    require_named_execution_arguments(parse_arguments(arguments))

execution_positional(setup) = [a.symbol for a in setup.specs if a.kind == :normal]
execution_keywords(setup) = [a.symbol for a in setup.specs if a.kind == :kw]

"""The empty, read-only dictionary shared by every `:mutable` execution without keywords.
Writing to it throws instead of changing the keywords of every later execution."""
const SHARED_EMPTY_EXECUTION_KARGS = Base.ImmutableDict{Any, Any}()

function preresolve(
    param::JoinPointParamExecutionFunction,
    st::Expr,
    withargs::Bool,
    sym_prefix::Symbol;
    setup::ExecutionSetup,
    typed = false
)
    st_base = ex_unwrap(st)
    withargs || return ([], [], st_base, [])
    require_named_execution_arguments(setup.specs)
    positional = execution_positional(setup)
    keywords = execution_keywords(setup)
    if typed
        info = Expr(
            :tuple,
            Expr(:(=), :args, Expr(:tuple, positional...)),
            Expr(
                :(=),
                :kargs,
                Expr(:tuple, Expr(:parameters, [Expr(:kw, s, s) for s in keywords]...))
            )
        )
        return ([], [], st_base, [info])
    end
    kargs =
        isempty(keywords) ? GlobalRef(@__MODULE__, :SHARED_EMPTY_EXECUTION_KARGS) :
        Expr(
            :call,
            GlobalRef(Base, :Dict),
            Expr(:vect, [Expr(:tuple, QuoteNode(s), s) for s in keywords]...)
        )
    # The dictionary is built before the argument vector. Both only read argument
    # variables, so the order is not observable, and an unread dictionary built
    # first can be dropped by the compiler.
    dictionary = gensym(sym_prefix)
    info = Expr(
        :let,
        Expr(:(=), dictionary, kargs),
        Expr(
            :block,
            Expr(
                :tuple,
                Expr(
                    :(=),
                    :args,
                    Expr(
                        :call,
                        GlobalRef(@__MODULE__, :mutable_call_args),
                        Expr(:tuple, positional...)
                    )
                ),
                Expr(:(=), :kargs, dictionary)
            )
        )
    )
    ([], [], st_base, [info])
end

# Generated execution keeps construction and runtime code in distinct phases.
# Unqualified @generated, @doc and @inline are reserved here for Base's macro bindings.
function is_base_macro(name, name_symbol, modules = (Base,))
    name == name_symbol && return true
    qualifier(q) = module_named(q, modules)
    ref = macro_reference(name, first(modules), qualifier, attributed_args)
    isnothing(ref) && return false
    owner, symbol = ref
    symbol == name_symbol && owner isa Module || return false
    owner in modules && return true
    # A GlobalRef can name a re-export. Compare the binding without expanding it.
    Base.invokelatest(isdefined, owner, symbol) || return false
    binding = Base.invokelatest(getfield, owner, symbol)
    any(m -> isdefined(m, symbol) && binding === getfield(m, symbol), modules)
end

# `q.@m` may carry attribute nodes.
attributed_args(name) =
    ex_isexpr(name, :(.)) && length(ex_args(name)) == 2 ? ex_args(name) : nothing

# Recursion over the tuple avoids allocating it for an indexed lookup.
module_named(_, ::Tuple{}) = nothing
module_named(q, modules::Tuple) =
    module_name_matches(q, modules[1]) ? modules[1] : module_named(q, Base.tail(modules))

function module_name_matches(q, owner::Module)
    (q === owner || q == nameof(owner)) && return true
    args = attributed_args(q)
    isnothing(args) && return false
    args[2] == QuoteNode(nameof(owner)) || return false
    parent = parentmodule(owner)
    parent !== owner && module_name_matches(args[1], parent)
end

function is_generated_marker(ex)
    ex_isexpr(ex, :macrocall) || return false
    is_base_macro(ex_args(ex)[1], Symbol("@generated"))
end

# Base macros that only add metadata to the method definition they wrap last.
const DEFINITION_METADATA_MACROS = Symbol.((
    "@assume_effects",
    "@constprop",
    "@inline",
    "@noinline",
    "@propagate_inbounds"
))
# Those taking settings before the definition, such as `@constprop :aggressive f(x) = ...`.
const DEFINITION_SETTING_MACROS = Symbol.(("@assume_effects", "@constprop"))

"""The expression that a known definition wrapper `ex` encloses, or `nothing`.

The wrappers are Core's and Base's `@doc` with a docstring and the Base macros in
`macros`. The enclosed expression may itself be a wrapper, or not a definition.
"""
function definition_wrapper_inner(ex, macros = DEFINITION_METADATA_MACROS)
    ex_isexpr(ex, :macrocall) || return nothing
    args = ex_args(ex)
    # `"doc" @generated f(...)` parses as `Core.@doc "doc" @generated f(...)`.
    length(args) == 4 &&
        is_base_macro(args[1], Symbol("@doc"), (Core, Base)) &&
        return args[4]
    for name in macros
        is_base_macro(args[1], name) || continue
        settings = name in DEFINITION_SETTING_MACROS
        return (settings ? length(args) >= 4 : length(args) == 3) ? args[end] : nothing
    end
    nothing
end

"""The inner expression of a known wrapper of a generated definition, or `nothing`."""
generated_wrapper_inner(ex) = definition_wrapper_inner(ex, (Symbol("@inline"),))

"""The generated marker that the known wrappers `ex` enclose, or `nothing`."""
function generated_wrapped_marker(ex)
    inner = generated_wrapper_inner(ex)
    isnothing(inner) && return nothing
    is_generated_marker(inner) ? inner : generated_wrapped_marker(inner)
end

"""Replace the generated marker inside the known wrappers `ex` by `f(marker)`."""
rewrap_generated(f, ex) =
    is_generated_marker(ex) ? f(ex) :
    Expr(:macrocall, ex_args(ex)[1:(end-1)]..., rewrap_generated(f, ex_args(ex)[end]))

"""Whether `x` is line metadata, which `strip_linenums!` removes from code blocks: a
line node, or the pointcut marker (`debug_marker`) that stands where one stood."""
is_line_metadata(x) =
    x isa LineNumberNode ||
    Meta.isexpr(x, :line) ||
    Meta.isexpr(x, :meta, 2) && x.args[1] === :aop

"""`Base.remove_linenums!` keeping a harmless first statement in each `@generated` body.

Base's macro also places that statement outside the generator, where a method with
keywords evaluates it on argument values instead of types. Quoted code is data, so its
line numbers are kept except in `\$` interpolations back at the code level.
"""
function strip_linenums!(ex, depth::Int = 0)
    ex isa Expr || return ex
    ex.head === :inert && return ex
    inner = ex.head === :quote ? depth + 1 : ex.head === :$ && depth > 0 ? depth - 1 : depth
    if depth == 0 && is_generated_marker(ex) && length(ex.args) == 3
        def = ex.args[3]
        if def isa Expr && def.head in (:function, :(=)) && length(def.args) == 2
            body = def.args[2]
            Meta.isexpr(body, :block) &&
                !isempty(body.args) &&
                is_line_metadata(body.args[1]) &&
                (body.args[1] = nothing)
        end
    end
    if depth == 0 && ex.head === :block
        filter!(!is_line_metadata, ex.args)
    end
    for a in ex.args
        a isa Expr && strip_linenums!(a, inner)
    end
    ex
end

function contains_generated_marker(ex)
    ex isa Expr || return false
    ex_head(ex) in (:quote, :inert) && return false
    is_generated_marker(ex) || any(contains_generated_marker, ex_args(ex))
end

"""`contains_generated_marker(ex)` that records the result for each function body met
inside `ex`, by object, in `owner.marker_bodies` (made at the first record), and reads
recorded bodies. The index walk asks about outer bodies before inner ones, so nested
definitions scan each node once. A scan that throws records nothing on its path, so
asking again throws the same error."""
function contains_generated_marker!(owner, ex)
    ex isa Expr || return false
    bodies = owner.marker_bodies
    found = isnothing(bodies) ? nothing : get(bodies, ex, nothing)
    isnothing(found) ? scan_generated_marker!(owner, ex) : found
end

function scan_generated_marker!(owner, ex::Expr)
    head = ex_head(ex)
    head in (:quote, :inert) && return false
    is_generated_marker(ex) && return true
    args = ex_args(ex)
    # Definitions keep their body at argument 2, as `extract` reads it. Recording
    # is only a cache, so `=` skips just the common plain-name assignment.
    body =
        head in (:function, :(->)) ||
        head === :(=) && length(args) == 2 && args[1] isa Expr ? 2 : 0
    for i in eachindex(args)
        a = args[i]
        a isa Expr || continue
        if i == body
            found = contains_generated_marker!(owner, a)
            bodies = owner.marker_bodies
            isnothing(bodies) && (bodies = owner.marker_bodies = IdDict{Expr, Bool}())
            bodies[a] = found
        else
            found = scan_generated_marker!(owner, a)
        end
        found && return true
    end
    false
end

generated_macro(ex) = is_generated_marker(ex) || !isnothing(generated_wrapped_marker(ex))

generated_boundary(type) =
    type isa FunctionDefinitionNode && !isnothing(type.generated) ||
    type isa MacroCallNode && generated_macro(type.full_expr)

function generated_signature_parts(signature)
    params = Symbol[]
    sig = signature
    while ex_isexpr(sig, :where)
        for p in ex_args(sig)[2:end]
            parts = parse_where_parameter(p)
            isnothing(parts) &&
                throw(ArgumentError("Generated execution requires named where parameters"))
            push!(params, parts.name)
        end
        sig = ex_args(sig)[1]
    end
    # The return annotation stays on the public method only.
    ex_isexpr(sig, :(::)) && length(ex_args(sig)) == 2 && (sig = ex_args(sig)[1])
    ex_isexpr(sig, :call) && ex_args(sig)[1] isa Symbol ||
        throw(ArgumentError("Generated execution requires an ordinary named signature"))
    # The generator sees every argument, keywords included, bound to its type.
    args = Symbol[]
    for arg in ex_args(sig)[2:end]
        for a in (ex_isexpr(arg, :parameters) ? ex_args(arg) : (arg,))
            push!(args, generated_argument_name(a))
        end
    end
    args, params
end

function generated_argument_name(arg)
    ex_isexpr(arg, :kw) && (arg = ex_args(arg)[1])
    ex_isexpr(arg, :(...)) && (arg = ex_args(arg)[1])
    ex_isexpr(arg, :(::)) && length(ex_args(arg)) == 2 && (arg = ex_args(arg)[1])
    # All-underscore names are write-only, so the construction cannot read them.
    arg isa Symbol && !write_only_name(arg) || throw(
        ArgumentError(
            "Generated execution supports named arguments only (no unnamed or destructured arguments)"
        )
    )
    arg
end

function generated_binding_contains(ex, params)
    ex isa Symbol && return ex in params
    ex isa Expr && return any(a -> generated_binding_contains(a, params), ex.args)
    false
end

function generated_function_lhs(ex)
    while ex_isexpr(ex, :where) || ex_isexpr(ex, :(::)) && length(ex_args(ex)) == 2
        ex = ex_args(ex)[1]
    end
    ex_isexpr(ex, :call)
end

function generated_binds(ex, params)
    # A short-form method binds its name, arguments and own where parameters,
    # so any mention of a where parameter in its signature stays rejected.
    generated_function_lhs(ex) && return generated_binding_contains(ex, params)
    any(in(params), call_binding_names!(Symbol[], ex))
end

const GENERATED_FORBIDDEN_CALLS = (:ccall, :cfunction, :foreigncall, :llvmcall, :new)
const GENERATED_COMPILER_MODULES = (Core, Core.Intrinsics, Base)

# Qualifiers are resolved only through bindings of Core and Base, never by
# evaluating user code, so a user module that shares a forbidden name stays callable.
function generated_compiler_module(q)
    q isa Symbol && return module_named(q, (Core, Base))
    ref = macro_reference(q, Main, generated_compiler_module)
    (isnothing(ref) || isnothing(ref[1])) && return nothing
    mod, name = ref
    mod in GENERATED_COMPILER_MODULES && isdefined(mod, name) || return nothing
    value = getglobal(mod, name)
    value in GENERATED_COMPILER_MODULES ? value : nothing
end

"""The name that the qualified or `GlobalRef` callee `f` gives in a compiler module, or
`nothing` for any other callee, such as a function of a user module with the same name."""
function compiler_qualified_name(f)
    ref = macro_reference(f, Main, generated_compiler_module)
    !isnothing(ref) && ref[1] in GENERATED_COMPILER_MODULES ? ref[2] : nothing
end

function generated_forbidden_call(f)
    f isa Symbol && return f in GENERATED_FORBIDDEN_CALLS
    ex_isexpr(f, :curly) && return get(ex_args(f), 1, nothing) == :new
    compiler_qualified_name(f) in GENERATED_FORBIDDEN_CALLS
end

function validate_generated_construction(ex, params, depth = 0)
    ex isa Expr || return nothing
    head, args = ex_parse(ex)
    if head in (:quote, :inert)
        for a in args
            issue = validate_generated_construction(a, params, depth + 1)
            isnothing(issue) || return issue
        end
        return nothing
    elseif head == :($) && depth > 0
        for a in args
            issue = validate_generated_construction(a, params, depth - 1)
            isnothing(issue) || return issue
        end
        return nothing
    end
    if depth == 0
        allowed = (
            :block,
            :call,
            :(.),
            :ref,
            :curly,
            :tuple,
            :vect,
            :vcat,
            :hcat,
            :row,
            :(=),
            :return,
            :if,
            :elseif,
            :for,
            :while,
            :generator,
            :filter,
            :local,
            :const,
            :global,
            :(&&),
            :(||),
            :(...),
            :comparison,
            :(<:),
            :(>:),
            :(::),
            :kw,
            :parameters,
            :string
        )
        head in allowed ||
            head in UPDATE_ASSIGNMENT_HEADS ||
            return ArgumentError("Unsupported generated construction AST head $head")
        if head == :call && !isempty(args) && generated_forbidden_call(args[1])
            return ArgumentError(
                "Compiler-only/constructor calls in generated construction are unsupported"
            )
        end
        binding = head == :(=) || head in UPDATE_ASSIGNMENT_HEADS
        if binding && !isempty(args) && generated_binds(args[1], params) ||
           head in (:local, :global, :const) && any(a -> generated_binds(a, params), args)
            return ArgumentError(
                "Generated construction cannot bind or redeclare a where parameter"
            )
        end
    end
    for a in args
        issue = validate_generated_construction(a, params, depth)
        isnothing(issue) || return issue
    end
    nothing
end

const GENERATED_ADVICE_KINDS = (:before, :after_returning, :after_throwing, :after)

"""Whether `body` is the expansion of a `@generated` definition: a statement `if` on
`Expr(:generated)`. Moved into a frame, its generator branch is no longer a method."""
is_expanded_generated_body(body) =
    Meta.isexpr(body, :block) &&
    any(s -> Meta.isexpr(s, :if) && Meta.isexpr(s.args[1], :generated), body.args)

function generated_construction_reason(type)
    issue = try
        _, params = generated_signature_parts(ex_args(type.full_expr)[1])
        validate_generated_construction(type.body_expr, params)
    catch err
        err isa ArgumentError || rethrow()
        err
    end
    isnothing(issue) ? nothing : issue.msg
end

function validate_generated_selected(type, advices; construction = nothing)
    active = any(name -> !isnothing(getfield(advices, name)), fieldnames(Advices))
    active || return nothing
    type isa FunctionDefinitionNode &&
        is_expanded_generated_body(type.body_expr) &&
        return ArgumentError(
            "Advice on an expanded @generated function is unsupported; weave the definition before macro expansion"
        )
    if type isa MacroCallNode && generated_macro(type.full_expr)
        return ArgumentError(
            "Advice on the @generated marker itself is unsupported; select its named execution"
        )
    end
    type isa FunctionDefinitionNode && !isnothing(type.generated) || return nothing
    isempty(type.generated.reason) || return ArgumentError(type.generated.reason)
    isnothing(advices.around) || return ArgumentError(
        "Generated execution does not support Around: the returned code cannot call a proceed closure"
    )
    isnothing(advices.after_completion) ||
        return ArgumentError("Generated execution does not support AfterCompletion")
    all(
        k -> getfield(advices, k) isa Union{Nothing, AdviceNoArg},
        GENERATED_ADVICE_KINDS
    ) ||
        return ArgumentError("Generated execution supports plain Advice only (no WithArgs)")
    reason = if isnothing(construction)
        generated_construction_reason(type)
    else
        get!(construction, type.full_expr) do
            generated_construction_reason(type)
        end
    end
    isnothing(reason) ? nothing : ArgumentError(reason)
end

# The closed whitelist proves independence from destination arguments, static
# parameters and unknown locals in the generator's returned runtime code.
function capturefree_generated_expr(ex; callback_body = false, bound = ())
    ex isa Symbol && return ex in bound
    ex isa QuoteNode && return true
    ex isa GlobalRef && return true
    ex isa LineNumberNode && return true
    ex isa Expr || return ex isa Union{Nothing, Number, AbstractString, Char}
    values = (:call, :ref, :(.), :tuple, :vect, :curly, :block)
    controls = (:return, :if, :(||), :(&&))
    ex.head in values || callback_body && ex.head in (controls..., :(=)) || return false
    if ex.head == :(=)
        length(ex.args) == 2 || return false
        lhs = ex.args[1]
        lhs isa GlobalRef || lhs isa Expr && lhs.head in (:ref, :(.)) || return false
    end
    ex.head == :call && return capturefree_generated_call(ex.args; callback_body, bound)
    all(a -> capturefree_generated_expr(a; callback_body, bound), ex.args)
end

# Keyword names are syntax keys; only their values are checked. `:parameters`
# is accepted only right after the callee, where Julia parses `f(; k = v)`.
function capturefree_generated_call(args; callback_body, bound)
    check(a) = capturefree_generated_expr(a; callback_body, bound)
    keyword(a) = Meta.isexpr(a, :kw, 2) && a.args[1] isa Symbol && check(a.args[2])
    for (i, a) in enumerate(args)
        if i == 1
            check(a) || return false
        elseif Meta.isexpr(a, :parameters)
            i == 2 || return false
            all(p -> keyword(p) || p isa Symbol && p in bound, a.args) || return false
        elseif Meta.isexpr(a, :kw)
            keyword(a) || return false
        else
            check(a) || return false
        end
    end
    true
end

"""Whether `code` is a capture-free callable of `arity`: 0, or 1 for a value or exception."""
function capturefree_generated_callback(code, arity = 0)
    if Meta.isexpr(code, :(->))
        params = code.args[1]
        params = Meta.isexpr(params, :tuple) ? params.args : Any[params]
        return length(params) == arity &&
               all(p -> p isa Symbol, params) &&
               capturefree_generated_expr(
                   code.args[2];
                   callback_body = true,
                   bound = params
               )
    end
    capturefree_generated_expr(code)
end

function decrement_generated_applied!(context, records)
    isnothing(context) && return
    for i in records
        d = context.records[i]
        context.records[i] = WeaveDiagnostic(
            d.kind,
            d.aspect_index,
            d.selected_count,
            d.applied_count - 1,
            d.advices,
            d.locations,
            d.message,
            d.exception,
            d.backtrace,
            d.message_fallback
        )
    end
end

"""Whether generated runtime code returns explicitly, bypassing code after it.

Quoted code is data except in `\$` interpolations back at the code level. The body of a
nested function can leave only that function, even through a macro expanded there.
"""
function generated_returns(ex, depth::Int = 0)
    ex isa Expr || return false
    ex.head === :inert && return false
    if depth == 0
        ex.head in (:return, :macrocall) && return true
        generated_nested_function(ex) && return generated_signature_returns(ex.args[1])
    end
    inner = ex.head === :quote ? depth + 1 : ex.head === :$ && depth > 0 ? depth - 1 : depth
    any(a -> generated_returns(a, inner), ex.args)
end

"""Whether `ex` defines a function with a body: `function`, `->` or a short-form method."""
generated_nested_function(ex) =
    length(ex.args) == 2 && (
        ex.head in (:function, :(->)) ||
        ex.head === :(=) && generated_function_lhs(ex.args[1])
    )

"""Whether defining a nested function with `signature` returns from the enclosing code.

Argument types and `where` bounds run where the function is defined; default values
and the return annotation run inside it.
"""
function generated_signature_returns(signature)
    signature isa Expr || return false
    head, args = signature.head, signature.args
    if head === :where
        return generated_signature_returns(args[1]) ||
               any(generated_returns, view(args, 2:length(args)))
    end
    # Arrow parameters spell a default with `=`, other signatures with `:kw`.
    defaulted = head in (:kw, :(=)) && length(args) == 2
    annotated = head === :(::) && length(args) == 2 && generated_function_lhs(args[1])
    (defaulted || annotated) && return generated_signature_returns(args[1])
    head in (:call, :tuple, :block, :parameters, :(...)) &&
        return any(generated_signature_returns, args)
    generated_returns(signature)
end

"""`code` with `nothing` after each label ending a path that supplies its value: Julia
accepts a label only as a statement. Quoted code and nested functions are kept."""
function generated_value_tail(code)
    code isa Expr || return code
    execution_label(code) && return Expr(:block, code, nothing)
    indices = if code.head === :block
        last = findlast(a -> !(a isa LineNumberNode || Meta.isexpr(a, :meta)), code.args)
        isnothing(last) ? () : (last,)
    elseif code.head in (:if, :elseif)
        2:length(code.args)
    elseif code.head === :let && length(code.args) == 2
        (2,)
    elseif code.head in (:&&, :||) && !isempty(code.args)
        (length(code.args),)
    else
        ()
    end
    args = code.args
    for i in indices
        child = generated_value_tail(code.args[i])
        child === code.args[i] && continue
        args === code.args && (args = copy(args))
        args[i] = child
    end
    args === code.args ? code : Expr(code.head, args...)
end

"""Wrap a generator's returned `code` at generation time in each layer's callbacks,
the innermost layer first, as ordinary execution advice nests."""
function generated_runtime_code(code, layers)
    # A terminal label has value nothing in a native return position, but cannot
    # supply the value of the assignment/try expression added by exit advice.
    any(layer -> any(!isnothing, layer[2:4]), layers) && (code = generated_value_tail(code))
    # Wrappers add no `return` and pass callbacks by name, so checking the
    # original code once gives every layer's verdict.
    any(layer -> !isnothing(layer[2]), layers) &&
        generated_returns(code) &&
        throw(
            ArgumentError(
                "Generated AfterReturning requires returned code without an explicit `return` or an unexpanded executable macro; use After or return the value as the last expression"
            )
        )
    for (before, after_returning, after_throwing, after) in Iterators.reverse(layers)
        if !isnothing(after_returning)
            result = gensym(:generated_result)
            code = Expr(
                :block,
                Expr(:(=), result, code),
                Expr(:call, after_returning, result),
                result
            )
        end
        isnothing(before) || (code = Expr(:block, Expr(:call, before), code))
        if !isnothing(after_throwing)
            caught = gensym(:generated_exception)
            code = Expr(
                :trycatch,
                code,
                Expr(
                    :block,
                    Expr(:(=), caught, Expr(:the_exception)),
                    Expr(:call, after_throwing, caught),
                    Expr(:call, GlobalRef(Base, :rethrow))
                )
            )
        end
        isnothing(after) || (code = Expr(:tryfinally, code, Expr(:call, after)))
    end
    code
end

function emit_generated_execution(aiset, macroex, metadata, call_generator)
    # Match ordinary generator order, highest precedence first, including
    # generator side effects.
    entries = Any[]
    for (index, layer) in enumerate(aiset.layers), kind in GENERATED_ADVICE_KINDS
        ai = getfield(layer, kind)
        isnothing(ai) && continue
        code = call_generator(ai.advice, ai.pointcut, ai.param)
        push!(entries, (; index, kind, ai, code))
    end
    arity(kind) = kind in (:after_returning, :after_throwing) ? 1 : 0
    if !all(e -> capturefree_generated_callback(e.code, arity(e.kind)), entries)
        err = ArgumentError(
            "Generated Advice requires a capture-free callback AST: use explicit GlobalRef bindings and literals; lexical names and opaque syntax are unsupported"
        )
        decrement_generated_applied!(metadata.context, metadata.records)
        isnothing(metadata.context) && throw(err)
        unsupported!(
            metadata.context,
            err,
            metadata.location;
            advices = unique!([e.kind for e in entries])
        )
        return macroex
    end
    marker = is_generated_marker(macroex) ? macroex : generated_wrapped_marker(macroex)
    def = ex_args(marker)[3]
    signature, body = ex_args(def)
    args, params = generated_signature_parts(signature)
    construction = gensym(:generated_construction)
    definitions = Any[Expr(:function, Expr(:call, construction, args..., params...), body)]
    # Callback names by layer, in GENERATED_ADVICE_KINDS order.
    layers = [Any[nothing for _ in GENERATED_ADVICE_KINDS] for _ in aiset.layers]
    for e in entries
        callback = gensym(Symbol(:generated_, e.kind))
        layers[e.index][findfirst(==(e.kind), GENERATED_ADVICE_KINDS)] = callback
        values = arity(e.kind) == 0 ? () : (Symbol(callback, "#value"),)
        push!(
            definitions,
            Expr(
                :function,
                Expr(:call, callback, values...),
                Expr(:block, debug_marker(e.ai.pointcut), Expr(:call, e.code, values...))
            )
        )
    end
    generator = Expr(
        :call,
        GlobalRef(@__MODULE__, :generated_runtime_code),
        Expr(:call, construction, args..., params...),
        QuoteNode(Tuple(Tuple.(layers)))
    )
    line = ex_args(marker)[2]
    # remove_linenums! may run after emission. A harmless first statement remains
    # for Base.@generated's body.args[1] convention even when the line is removed.
    publicbody = Expr(:block, line, nothing, generator)
    rewritten = rewrap_generated(macroex) do marker
        Expr(:macrocall, ex_args(marker)[1], line, Expr(ex_head(def), signature, publicbody))
    end
    push!(definitions, rewritten)
    Expr(:block, definitions...)
end


# Generated methods retain this owner. Its live aspect array owns the defining
# modules through each Aspect, including entries replaced after registration.
struct RegisteredWeaver
    # Abstract so a view is held itself; converting it would detach the live array.
    aspects::AbstractVector{Aspect}
    config::AspConfig
    sym_prefix::Symbol
    precedence
    introductions::AbstractVector{<:Introduction}
end

# This binding belongs to the registered module, never to a global module cache.
const registered_weaver_slot = Symbol("#AspectWeaver#registered_weaver")

"""
State of the registration slot `registered_weaver_slot` of one module:

- `SlotAbsent`: the module has no such binding.
- `SlotPublished`: a `const` `Ref{RegisteredWeaver}` holding the latest successful
  registration. Each generated method keeps its own owner, so the slot only names the
  registration that `@useasp` and `inspect_aspects` read.
- `SlotForeign`: any other binding of the reserved name. Registration is refused.

`publish_registration!` is the only transition: `SlotAbsent` to `SlotPublished`, or
`SlotPublished` to `SlotPublished` with a new owner. `setupasp` calls it only after the
generated APIs were installed. The model in `formal/tla/Registration.tla` checks this
protocol; registrations of one module are assumed not to run concurrently.
"""
@enum RegistrationSlotState SlotAbsent SlotPublished SlotForeign

"""The state of the registration slot of `scope` and, when published, its `Ref`."""
function registration_slot(scope::Module)
    # The registration may have been published after the caller's world began.
    Base.invokelatest(isdefined, scope, registered_weaver_slot) ||
        return (SlotAbsent, nothing)
    slot = Base.invokelatest(getfield, scope, registered_weaver_slot)
    slot isa Ref{RegisteredWeaver} ? (SlotPublished, slot) : (SlotForeign, nothing)
end

const registered_foreign_slot = "reserved AspectWeaver registration binding already exists"

"""Publish `owner` as the latest registration of `scope`."""
function publish_registration!(scope::Module, owner::RegisteredWeaver)
    state, slot = registration_slot(scope)
    if state === SlotPublished
        slot[] = owner
    elseif state === SlotAbsent
        Core.eval(scope, :(const $registered_weaver_slot = $(Ref(owner))))
    else
        throw(ArgumentError(registered_foreign_slot))
    end
    nothing
end

# With `macro_body`, `ex` is the body of a registered macro, woven as `@weave` weaves
# its body: evaluated as one block, with its literal includes run at run time.
function (owner::RegisteredWeaver)(
    ex,
    dir;
    preserve_source::Bool = false,
    introduction_context = nothing,
    call_scope::Symbol = :fragment,
    macro_body::Bool = false
)
    input = macro_body && Meta.isexpr(ex, :block) ? Expr(:toplevel, ex) : ex
    GC.@preserve owner begin
        weave(
            input,
            owner.aspects;
            config = owner.config,
            dir,
            sym_prefix = owner.sym_prefix,
            precedence = owner.precedence,
            introductions = owner.introductions,
            preserve_source,
            introduction_context,
            call_scope,
            _toplevel = !macro_body
        )
    end
end

function registered_source(
    owner::RegisteredWeaver,
    path::AbstractString,
    call_scope::Symbol
)
    path = abspath(path)
    owner(read_source(path), dirname(path); call_scope)
end

"""The `call_scope` keyword of a registered API call; any other keyword is an error."""
function registered_call_scope(keywords::NamedTuple, f, arg)
    call_scope =
        isdefined(keywords, :call_scope) ? getfield(keywords, :call_scope) : :fragment
    call_scope isa Symbol ||
        throw(TypeError(Symbol("keyword argument"), :call_scope, Symbol, call_scope))
    keys(keywords) == () || keys(keywords) == (:call_scope,) || Base.kwerr(keywords, f, arg)
    call_scope
end

# Name suffix, input kind, typed argument, and whether the woven result is evaluated.
const registered_entry_variants = (
    (:_code, :code, :(ex::$Expr), true),
    (:_src, :src, :(path::$AbstractString), true),
    (:_code_nr, :code, :(ex::$Expr), false),
    (:_src_nr, :src, :(path::$AbstractString), false)
)

"""The plain and `Core.kwcall` methods of one registered entry, as definitions for `scope`."""
function registered_entry_methods(
    name::Symbol,
    input::Symbol,
    arg::Expr,
    registers::Bool,
    asp_impl::RegisteredWeaver,
    scope::Module
)
    argname = arg.args[1]
    # Without a call scope, code entries rely on the weaver's keyword default.
    function body(call_scope)
        woven = if input === :code
            call_scope === nothing ? :($asp_impl($argname, $pwd())) :
            :($asp_impl($argname, $pwd(); call_scope))
        else
            :($registered_source(
                $asp_impl,
                $argname,
                $(something(call_scope, QuoteNode(:fragment)))
            ))
        end
        registers ? :($register($woven, $scope)) : woven
    end
    (
        :(function $name($(copy(arg)))
            $(body(nothing))
        end),
        :(function $(Core).kwcall(keywords::$NamedTuple, ::$typeof($name), $(copy(arg)))
            call_scope = $registered_call_scope(keywords, $name, $argname)
            $(body(:call_scope))
        end)
    )
end

# Whether a definition in `scope` would create its own binding for a name that
# is only visible through `using`, as the generated `@debug` does in a module.
@static if isdefined(Base, :binding_kind)
    # Binding partitions let a definition shadow an implicit binding even after use.
    registered_binding_shadowable(scope::Module, name::Symbol) =
        Base.invokelatest(() -> Base.is_some_implicit(Base.binding_kind(scope, name)))
else
    # Earlier, the first lookup fixes an implicit binding, after which a definition
    # is an error; this check must therefore precede any lookup of the name.
    registered_binding_shadowable(scope::Module, name::Symbol) =
        !Base.isbindingresolved(scope, name)
end

# Re-registration replaces methods of functions the scope already owns. Any
# other binding is checked up front because evaluating the entries stops at the
# first failing definition, leaving the earlier ones in place.
function registered_binding_compatible(scope::Module, name::Symbol)
    registered_binding_shadowable(scope, name) && return true
    Base.invokelatest(isdefined, scope, name) || return true
    Base.invokelatest(Base.binding_module, scope, name) === scope &&
        Base.invokelatest(isconst, scope, name) &&
        Base.invokelatest(getfield, scope, name) isa Function
end

# Incremental precompilation rejects any method replacement, as native Julia does.
registered_precompiling() =
    ccall(:jl_generating_output, Cint, ()) != 0 && Base.JLOptions().incremental != 0

const registered_invalid_config = "preserve_module requires a nonempty newname_prefix or newname_suffix"

# The method of `name` in `scope` for exactly these argument types, if any.
function registered_method(scope::Module, name::Symbol, types::Tuple)
    Base.invokelatest(isdefined, scope, name) || return nothing
    f = Base.invokelatest(getfield, scope, name)
    f isa Function || return nothing
    sig = Tuple{typeof(f), types...}
    for method in Base.invokelatest(methods, f)
        method.sig == sig && return method
    end
    nothing
end

registered_method_exists(scope::Module, name::Symbol, types::Tuple) =
    registered_method(scope, name, types) !== nothing

# Whether `name` has a `Core.kwcall` method for exactly these argument types.
function registered_keyword_method_exists(scope::Module, name::Symbol, types::Tuple)
    Base.invokelatest(isdefined, scope, name) || return false
    f = Base.invokelatest(getfield, scope, name)
    f isa Function || return false
    arguments = (NamedTuple, typeof(f), types...)
    signature = Tuple{typeof(Core.kwcall), arguments...}
    any(m -> m.sig == signature, Base.invokelatest(methods, Core.kwcall, arguments))
end

function registered_signature_conflict(f::Function, types::Tuple)
    signature = Tuple{typeof(f), types...}
    for method in Base.invokelatest(methods, f, types)
        method.sig == signature && continue
        # A broader method remains available outside this entry's inputs. A
        # narrower or ambiguous one could intercept those inputs after registration.
        typeintersect(signature, method.sig) === Union{} && continue
        Base.morespecific(signature, method.sig) || return method
    end
    nothing
end

function registered_dispatch_conflict(scope::Module, name::Symbol, types::Tuple)
    f = Base.invokelatest(getfield, scope, name)
    conflict = registered_signature_conflict(f, types)
    isnothing(conflict) || return conflict
    # Function entries also define kwcall; macros receive their syntax positionally.
    length(types) == 1 ?
    registered_signature_conflict(Core.kwcall, (NamedTuple, typeof(f), types...)) : nothing
end

"""The four generated function names and two macro names for a toolset header."""
function registered_generated_names(header::Symbol)
    macro_names = (header, Symbol(header, :_nr))
    functions = Tuple(Symbol(header, suffix) for (suffix,) in registered_entry_variants)
    (functions, macro_names, map(name -> Symbol("@", name), macro_names))
end

"""The argument types of each generated method, in the order of the generated names."""
registered_generated_signatures() = (
    ((arg.args[2],) for (_, _, arg) in registered_entry_variants)...,
    ((LineNumberNode, Module, Any) for _ = 1:2)...
)

"""Why `setupasp` would refuse to register `header` in `scope`, or `nothing`."""
function registration_refusal(scope::Module, header::Symbol)
    first(registration_slot(scope)) === SlotForeign && return registered_foreign_slot
    functions, _, macros = registered_generated_names(header)
    generated_names = (functions..., macros...)
    for name in generated_names
        registered_binding_compatible(scope, name) ||
            return "generated API name $name conflicts with an existing binding"
    end
    definitions = IdDict{Any, Dict{Tuple, Symbol}}()
    for (name, types) in zip(generated_names, registered_generated_signatures())
        registered_binding_shadowable(scope, name) && continue
        Base.invokelatest(isdefined, scope, name) || continue
        function_value = Base.invokelatest(getfield, scope, name)
        signatures = get!(() -> Dict{Tuple, Symbol}(), definitions, function_value)
        haskey(signatures, types) &&
            return "generated API names $(signatures[types]) and $name alias the same function with overlapping signatures"
        signatures[types] = name
        method = registered_method(scope, name, types)
        owner = isnothing(method) ? nothing : registered_method_owner(method)
        if !isnothing(owner) && owner.config.toolsetname_header !== header
            previous = owner.config.toolsetname_header
            return "generated API name $name for toolsetname_header=$(repr(header)) conflicts with an entry from toolsetname_header=$(repr(previous))"
        end
        conflict = registered_dispatch_conflict(scope, name, types)
        isnothing(conflict) ||
            return "generated API name $name conflicts with an existing method $(conflict.sig) that can intercept supported inputs"
    end
    # Each generated method owns its registration, so an identical method cannot
    # be kept; reject the replacement before any definition is evaluated.
    if registered_precompiling()
        for (name, types) in zip(generated_names, registered_generated_signatures())
            # A definition shadows a name visible through `using` and replaces nothing.
            registered_binding_shadowable(scope, name) && continue
            shown = join(("::$type" for type in types), ", ")
            # Function entries also define kwcall; macros receive their syntax positionally.
            replaced =
                registered_method_exists(scope, name, types) ?
                "generated method $name($shown)" :
                length(types) == 1 && registered_keyword_method_exists(scope, name, types) ?
                "keyword method of $name($shown)" : nothing
            isnothing(replaced) && continue
            return "setupasp cannot replace the $replaced during precompilation; register once per module or use a distinct toolsetname_header"
        end
    end
    nothing
end

# Each generated method embeds its owner, including registrations older than the
# module's current-registration slot.
registered_code_owner(x) = x isa RegisteredWeaver ? x : nothing
registered_code_owner(x::QuoteNode) = registered_code_owner(x.value)
registered_code_owner(x::Expr) = registered_code_owner_in(x.args)

function registered_code_owner_in(code)
    for node in code
        owner = registered_code_owner(node)
        isnothing(owner) || return owner
    end
    nothing
end

function registered_method_owner(method::Method)
    method.source === nothing && return nothing
    registered_code_owner_in(Base.uncompressed_ast(method).code)
end

registered_method_generated(method::Method) = !isnothing(registered_method_owner(method))

"""
    check_registration(scope::Module; config = AspConfig(), toolsetname_header = config.toolsetname_header)

Report what `setupasp(aspects; scope, config)` would define in `scope`, without
changing `scope`. The result is a `NamedTuple`:

- `functions`: the four generated function names, such as `(:asp_code, :asp_src, :asp_code_nr, :asp_src_nr)`.
- `macros`: the two generated macro names, such as `(Symbol("@asp"), Symbol("@asp_nr"))`.
- `existing`: the generated names that already have their own binding in `scope`.
- `registered`: the names in `existing` whose generated method came from an earlier `setupasp`.
- `conflicts`: the names in `existing` with incompatible bindings or methods that can intercept the generated entry's inputs.
- `allowed`: whether `setupasp` would register; re-registration replaces the earlier methods.
- `reason`: the `ArgumentError` message of `setupasp` when it is not allowed, otherwise `nothing`.

A name already generated by a different toolset header prevents registration.
An existing method that would take precedence or cause ambiguity on supported
inputs also prevents registration; broader and disjoint methods may coexist.
During package precompilation, replacing a generated method is not allowed. The
aspects, `precedence` and `introductions` are not checked.
"""
function check_registration(
    scope::Module;
    config::AspConfig = AspConfig(),
    toolsetname_header::Symbol = config.toolsetname_header
)
    functions, _, macros = registered_generated_names(toolsetname_header)
    existing = Symbol[]
    registered = Symbol[]
    conflicts = Symbol[]
    for (name, types) in zip((functions..., macros...), registered_generated_signatures())
        # A name visible only through `using` is shadowed and must stay unresolved.
        registered_binding_shadowable(scope, name) && continue
        Base.invokelatest(isdefined, scope, name) || continue
        push!(existing, name)
        if !registered_binding_compatible(scope, name)
            push!(conflicts, name)
            continue
        end
        method = registered_method(scope, name, types)
        method !== nothing &&
            method.module === scope &&
            registered_method_generated(method) &&
            push!(registered, name)
        isnothing(registered_dispatch_conflict(scope, name, types)) ||
            push!(conflicts, name)
    end
    reason =
        isvalid(config) ? registration_refusal(scope, toolsetname_header) :
        registered_invalid_config
    (;
        functions,
        macros,
        existing,
        registered,
        conflicts,
        allowed = reason === nothing,
        reason
    )
end

function setupasp(
    aspects::AbstractVector{Aspect};
    config::AspConfig = AspConfig(),
    scope::Module = Main,
    sym_prefix::Symbol = gensym(),
    precedence = Pair{Symbol, Symbol}[],
    introductions = Introduction[]
)
    isvalid(config) || throw(ArgumentError(registered_invalid_config))
    aspect_order(aspects, precedence)
    validate_introductions(introductions)
    header = config.toolsetname_header
    refusal = registration_refusal(scope, header)
    refusal === nothing || throw(ArgumentError(refusal))
    functions, macro_names = registered_generated_names(header)
    asp_impl = RegisteredWeaver(aspects, config, sym_prefix, precedence, introductions)
    entries = Expr[]
    for (name, (_, input, arg, registers)) in zip(functions, registered_entry_variants)
        append!(
            entries,
            registered_entry_methods(name, input, arg, registers, asp_impl, scope)
        )
    end

    result = Base.eval(
        scope,
        quote
            $(entries...)
            macro $(macro_names[1])(ex)
                $esc(
                    $weaving_macro_result(
                        ex,
                        $asp_impl(
                            ex,
                            $source_directory($getfield(__source__, :file));
                            macro_body = true
                        )
                    )
                )
            end
            macro $(macro_names[2])(ex)
                $QuoteNode(
                    $asp_impl(
                        ex,
                        $source_directory($getfield(__source__, :file));
                        macro_body = true
                    )
                )
            end
        end
    )
    # Publish only after the generated APIs have been installed successfully.
    publish_registration!(scope, asp_impl)
    result
end

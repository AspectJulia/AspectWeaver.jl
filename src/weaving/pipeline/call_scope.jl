# This source-only analysis intentionally accepts a bounded lexical grammar. It
# never executes user definitions or guesses storage from a binding's value.
mutable struct CallLexicalScope
    parent::Union{Nothing, CallLexicalScope}
    candidates::Set{Symbol}
    forced::Set{Symbol}
    globals::Set{Symbol}
    locals::Set{Symbol}
    captured::Set{Symbol}
    unsafe::Bool
    # The body of a `struct` definition, which this analysis leaves opaque.
    struct_body::Bool
    # A top-level statement that declares a `local`. Lowering runs the statement
    # as one thunk, so the local spans it, while its other assignments are global.
    toplevel_statement::Bool
    # The first construct that made this scope unsafe, with its location when
    # known, for the rejection message.
    unsafe_reason::Union{Nothing, String}
    # Nesting level from the root or module scope.
    level::Int32
    closure_depth::Int
    # Owners of names this scope leaves to its parents, with `nothing` for a
    # global. Only every `CALL_OWNER_CACHE_STRIDE`th nesting level keeps them,
    # once every binding is collected; shallow lookups walk the parents.
    inherited::Union{Nothing, Dict{Symbol, Union{Nothing, CallLexicalScope}}}
end

const CALL_OWNER_CACHE_STRIDE = 8

CallLexicalScope(parent) = CallLexicalScope(
    parent,
    Set{Symbol}(),
    Set{Symbol}(),
    Set{Symbol}(),
    Set{Symbol}(),
    Set{Symbol}(),
    false,
    false,
    false,
    nothing,
    isnothing(parent) ? 0 : parent.level + 1,
    isnothing(parent) ? 0 : parent.closure_depth,
    nothing
)

"""
Mark `scope` unsafe, keeping the first `reason` that is recorded for it.
"""
function mark_call_scope_unsafe!(scope, reason)
    scope.unsafe = true
    isnothing(scope.unsafe_reason) && (scope.unsafe_reason = reason)
    scope
end

"""
Description of construct `kind` for a rejection message, with the location of
`line` when it is a `LineNumberNode`.
"""
call_construct_reason(kind, line) =
    line isa LineNumberNode ? "$kind at $(something(line.file, :none)):$(line.line)" : kind

"""Source spelling of macro name `x`, such as `Threads.@spawn`."""
call_macro_name(x) =
    x isa GlobalRef ? "$(x.mod).$(x.name)" :
    ex_isexpr(x, :.) && length(ex_args(x)) == 2 && ex_args(x)[2] isa QuoteNode ?
    "$(call_macro_name(ex_args(x)[1])).$(ex_args(x)[2].value)" : string(x)

const CALL_UNSAFE_CONSTRUCT_KINDS = Dict{Symbol, String}(
    :generator => "generator",
    :comprehension => "comprehension",
    :try => "try block",
    :catch => "catch block",
    :macro => "macro definition",
    :softscope => "softscope expression",
    :escape => "escape expression",
    :with => "with expression",
    :thunk => "thunk expression",
    :opaque_closure => "opaque closure"
)

function call_binding_owner(scope, name)
    while !isnothing(scope.parent)
        name in scope.globals && return nothing
        name in scope.locals && return scope
        inherited = scope.inherited
        isnothing(inherited) || return inherited_binding_owner(inherited, scope, name)
        scope = scope.parent
    end
    nothing
end

@noinline inherited_binding_owner(inherited, scope, name) =
    get!(() -> call_binding_owner(scope.parent, name), inherited, name)

"""
Collect the names that the binding side `ex` binds. With `signature`, `ex` is a
parameter of a method signature, so a specialization annotation such as
`@nospecialize(x = 1)` binds the names of the declaration it wraps.
"""
function call_binding_names!(names, ex; signature = false)
    if ex isa Symbol
        push!(names, ex)
    elseif ex isa Expr
        head, args = ex_parse(ex)
        if head in (:tuple, :parameters)
            foreach(a -> call_binding_names!(names, a; signature), args)
        elseif (head in (:(::), :kw, :(=), :(...)) && !isempty(args)) ||
               (signature && signature_annotation(ex))
            # An anonymous `::T` binds nothing; its type only reads names.
            binding = argument_declaration(ex, DEFINITION_DEFAULT_HEADS; signature).binding
            isnothing(binding) || call_binding_names!(names, binding)
        end
    end
    names
end

"""
Collect the names a `local` or `global` declaration item binds. A method
definition such as `local function f(x) ... end` or `local f(x)::T where {T} = ...`
declares its function name; other calls in the item only read names.
"""
function call_declared_names!(names, ex)
    head, args = ex_parse(ex)
    if head in (:function, :(=)) && !isempty(args)
        named = get_function_head(args[1])
        if !isnothing(named)
            named[1] isa Symbol && push!(names, named[1])
            return names
        end
    end
    call_binding_names!(names, ex)
end

"""
The right-hand side of the default of parameter declaration `ex`, wrapped in a
1-tuple, or `nothing` without a default. As in `argument_declaration`, a default
may be inside or outside a specialization annotation.
"""
function call_default_value(ex)
    if signature_annotation(ex)
        inner = ex.args[3]
        definition_default(inner) && return (inner.args[2],)
    end
    definition_default(ex) ? (ex.args[2],) : nothing
end

"""Parameter declarations of a method in evaluation order: positional, then keywords."""
function call_parameter_declarations(parameters)
    declarations = Any[a for a in parameters if !ex_isexpr(a, :parameters)]
    for a in parameters
        ex_isexpr(a, :parameters) && append!(declarations, ex_args(a))
    end
    filter!(a -> !(a isa LineNumberNode), declarations)
end

"""
Call `f` on each subexpression that evaluating `quoted` runs: the interpolations
whose `\$` count reaches the enclosing quote count. `:inert` never interpolates.
"""
function foreach_quote_interpolation(f, quoted, depth = 0)
    quoted isa Expr || return
    head, args = ex_parse(quoted)
    if head == :quote
        foreach(a -> foreach_quote_interpolation(f, a, depth + 1), args)
    elseif head == :$ && depth == 1
        foreach(f, args)
    elseif head != :inert
        level = head == :$ ? depth - 1 : depth
        foreach(a -> foreach_quote_interpolation(f, a, level), args)
    end
end

call_let_method(binding) =
    ex_isexpr(binding, :(=)) && has_function_head(first(ex_args(binding)))

function call_scope_analysis(st)
    root = CallLexicalScope(nothing)
    scopes = [root]
    owners = IdDict{Expr, CallLexicalScope}()
    # Value initializers use the preceding scope; methods use their new let scope.
    let_scopes = IdDict{Expr, Vector{CallLexicalScope}}()
    # Each default of a method definition with the scope it is evaluated in.
    default_scopes = IdDict{Expr, Vector{Tuple{Any, CallLexicalScope}}}()
    # The last line seen by `collect_scope`, which locates an unsafe construct.
    line = Ref{Union{Nothing, LineNumberNode}}(nothing)
    # Only the first reason of a scope is kept, so later ones are not formatted.
    function unsafe!(scope, kind, at = line[])
        # These constructs make a global scope unsafe, as beside the statement.
        scope.toplevel_statement && (scope = scope.parent)
        isnothing(scope.unsafe_reason) ?
        mark_call_scope_unsafe!(scope, call_construct_reason(kind, at)) :
        (scope.unsafe = true; scope)
    end
    function collect_statement(ex, scope)
        if ex isa Expr && !ex_isexpr(ex, :toplevel) && declares_local(ex)
            child = CallLexicalScope(scope)
            child.toplevel_statement = true
            push!(scopes, child)
            scope = child
        end
        collect_scope(ex, scope)
    end
    function collect_scope(ex, scope)
        ex isa LineNumberNode && (line[] = ex)
        ex isa Expr || return
        head, args = ex_parse(ex)
        head == :inert && return
        if head == :quote
            foreach_quote_interpolation(a -> collect_scope(a, scope), ex)
            return
        end
        owners[ex] = scope
        if head == :function && length(args) == 1 && args[1] isa Symbol
            push!(scope.candidates, args[1])
            return
        end
        named =
            head in (:function, :(=)) && !isempty(args) ? get_function_head(args[1]) :
            nothing
        isfunction = head in (:function, :(->)) || (head == :(=) && !isnothing(named))
        if isfunction && length(args) == 2
            if !isnothing(named) && named[1] isa Symbol
                push!(scope.candidates, named[1])
            end
            child = CallLexicalScope(scope)
            child.closure_depth += 1
            push!(scopes, child)
            parameters =
                !isnothing(named) ? named[2] :
                lambda_arguments(head == :(->) ? args[1] : anonymous_signature(args[1]))
            foreach(a -> call_binding_names!(child.forced, a; signature = true), parameters)
            # Each parameter position is a declaration, so an anonymous `x = f`
            # there is a default, not an assignment. A default inside a
            # specialization annotation, `@nospecialize(y = x)`, is one too.
            # Julia evaluates the defaults in other methods of the closure than
            # the body, so they read and assign enclosing locals through a capture.
            # A positional default sees the earlier positional parameters, a
            # keyword default all of them and the earlier keywords; any other name,
            # including a destructured one, a later parameter's or a body local's,
            # is the enclosing binding. Each default is collected in a scope of its
            # own below one holding the visible parameters.
            declarations = call_parameter_declarations(parameters)
            if any(!isnothing ∘ call_default_value, declarations)
                sites = default_scopes[ex] = Tuple{Any, CallLexicalScope}[]
                current = CallLexicalScope(scope)
                current.closure_depth += 1
                push!(scopes, current)
                visible = Symbol[]
                for declaration in declarations
                    value = call_default_value(declaration)
                    if !isnothing(value)
                        if !isempty(visible)
                            current = CallLexicalScope(current)
                            push!(scopes, current)
                            union!(current.forced, visible)
                            empty!(visible)
                        end
                        site = CallLexicalScope(current)
                        push!(scopes, site)
                        push!(sites, (value[1], site))
                        collect_scope(value[1], site)
                        # Positional defaults run in separate methods and keyword
                        # ones in one, so a declaration in a default has no single
                        # scope here.
                        isempty(site.forced) && isempty(site.globals) || unsafe!(
                            site,
                            "local or global declaration in a parameter default"
                        )
                    end
                    binding = argument_declaration(
                        declaration,
                        DEFINITION_DEFAULT_HEADS;
                        signature = true
                    ).binding
                    binding isa Symbol && push!(visible, binding)
                end
            end
            ex_head(args[1]) in (:where, :(::)) && unsafe!(
                child,
                ex_head(args[1]) == :where ? "where clause of a method signature" :
                "return type annotation of a method signature"
            )
            collect_scope(args[2], child)
            return
        elseif head == :let && length(args) == 2
            # As in Julia, each binding opens a scope nested in the previous one,
            # so a later right-hand side reads and assigns earlier bindings.
            current = scope
            rhs_scopes = let_scopes[ex] = CallLexicalScope[]
            bindings = ex_isexpr(args[1], :block) ? ex_args(args[1]) : [args[1]]
            for binding in bindings
                binding isa LineNumberNode && continue
                ismethod = call_let_method(binding)
                if !ismethod
                    push!(rhs_scopes, current)
                    ex_isexpr(binding, :(=)) && collect_scope(ex_args(binding)[2], current)
                end
                current = CallLexicalScope(current)
                push!(scopes, current)
                if ismethod
                    name = first(get_function_head(first(ex_args(binding))))
                    name isa Symbol && push!(current.forced, name)
                    push!(rhs_scopes, current)
                    collect_scope(binding, current)
                else
                    call_binding_names!(current.forced, binding)
                end
            end
            if current === scope
                current = CallLexicalScope(scope)
                push!(scopes, current)
            end
            collect_scope(args[2], current)
            return
        elseif head == :for && length(args) == 2
            # As in Julia, each range nests the loops after it: a later range runs
            # in a scope holding the earlier iteration variables, and the body
            # binds fresh copies of every iteration variable.
            bindings = filter(
                b -> !(b isa LineNumberNode),
                ex_isexpr(args[1], :block) ? ex_args(args[1]) : [args[1]]
            )
            current = scope
            for (i, binding) in enumerate(bindings)
                ex_isexpr(binding, :(=)) && collect_scope(ex_args(binding)[2], current)
                i == length(bindings) && break
                current = CallLexicalScope(current)
                push!(scopes, current)
                if ex_isexpr(binding, :(=))
                    call_binding_names!(current.forced, ex_args(binding)[1])
                else
                    unsafe!(current, "for-loop iteration specification")
                end
            end
            body = CallLexicalScope(current)
            push!(scopes, body)
            for binding in bindings
                if ex_isexpr(binding, :(=))
                    call_binding_names!(body.forced, ex_args(binding)[1])
                else
                    unsafe!(body, "for-loop iteration specification")
                end
            end
            collect_scope(args[2], body)
            return
        elseif head == :while && length(args) == 2
            collect_scope(args[1], scope)
            child = CallLexicalScope(scope)
            push!(scopes, child)
            collect_scope(args[2], child)
            return
        elseif head == :block && !isempty(args) && first(args) isa StaticInclude
            # Included statements run through Core.eval in the module, even when
            # the include expression is inside a local or opaque parent scope.
            child = CallLexicalScope(nothing)
            push!(scopes, child)
            for arg in args
                collect_scope(arg, ex_isexpr(arg, :toplevel) ? child : scope)
            end
            return
        elseif head == :module
            child = CallLexicalScope(nothing)
            push!(scopes, child)
            body = last(args)
            if ex_isexpr(body, :block)
                owners[body] = child
                foreach(a -> collect_statement(a, child), ex_args(body))
            else
                collect_scope(body, child)
            end
            return
        elseif head == :toplevel && isnothing(scope.parent)
            foreach(a -> collect_statement(a, scope), args)
            return
        elseif head == :struct
            # Julia runs a struct body, inner constructors included, in a local
            # scope of its own when it defines the type. Its bindings are not
            # modeled, so calls inside it are rejected. Outside it, the
            # definition only binds the global type name: an enclosing global
            # scope stays analyzable, and a local one is made unsafe below.
            child = CallLexicalScope(scope)
            unsafe!(child, "struct definition $(length(args) >= 2 ? args[2] : "")")
            child.struct_body = true
            push!(scopes, child)
            foreach(a -> collect_scope(a, child), args)
            return
        elseif head in (:local, :global)
            names = head == :local ? scope.forced : scope.globals
            foreach(a -> call_declared_names!(names, a), args)
        elseif head == :(=) || head in UPDATE_ASSIGNMENT_HEADS
            call_binding_names!(scope.candidates, args[1])
        elseif head in (:generator, :comprehension, :try, :catch) &&
               (isnothing(scope.parent) || scope.toplevel_statement)
            # At a global scope these constructs run in local scopes of their own,
            # whose bindings are not modeled, so calls inside them are rejected.
            # Their locals cannot reach the globals or later definitions beside
            # them, so the global scope stays analyzable, as for `struct`. An unsafe
            # child still reaches the locals of a statement scope below.
            child = CallLexicalScope(scope)
            unsafe!(child, CALL_UNSAFE_CONSTRUCT_KINDS[head])
            push!(scopes, child)
            foreach(a -> collect_scope(a, child), args)
            return
        elseif head in (
            :generator,
            :comprehension,
            :try,
            :macro,
            :macrocall,
            :catch,
            :softscope,
            :escape,
            :with,
            :thunk,
            :opaque_closure
        )
            if head == :macrocall
                at = length(args) >= 2 && args[2] isa LineNumberNode ? args[2] : line[]
                unsafe!(
                    scope,
                    "macro call $(isempty(args) ? "" : call_macro_name(args[1]))",
                    at
                )
            else
                unsafe!(scope, CALL_UNSAFE_CONSTRUCT_KINDS[head])
            end
        elseif head == :call && !isempty(args) && args[1] in (:eval, :include)
            unsafe!(scope, "call to $(args[1])")
        end
        foreach(a -> collect_scope(a, scope), args)
    end
    collect_statement(st, root)
    # An opaque child can hide references to any enclosing local. Do not infer
    # an uncaptured slot in that owner merely because the visible child body has
    # no such reference. Separate top-level/module globals cannot be boxed.
    for scope in scopes
        scope.unsafe || continue
        parent = scope.parent
        while !isnothing(parent) && !isnothing(parent.parent)
            # Parents precede children, so an unsafe parent has already propagated.
            parent.unsafe && break
            mark_call_scope_unsafe!(parent, scope.unsafe_reason)
            parent = parent.parent
        end
    end
    # Parents precede children, so assignment in a nested scope can find an
    # existing outer local even when its definition appears later in the source.
    for scope in scopes
        isnothing(scope.parent) && continue
        union!(scope.locals, scope.forced)
        if !scope.toplevel_statement
            for name in setdiff(scope.candidates, scope.globals)
                isnothing(call_binding_owner(scope.parent, name)) &&
                    push!(scope.locals, name)
            end
        end
        setdiff!(scope.locals, scope.globals)
    end
    for scope in scopes
        if scope.level > 0 && scope.level % CALL_OWNER_CACHE_STRIDE == 0
            scope.inherited = Dict{Symbol, Union{Nothing, CallLexicalScope}}()
        end
    end
    function references(ex, scope)
        if ex isa Symbol
            owner = call_binding_owner(scope, ex)
            !isnothing(owner) &&
                owner.closure_depth < scope.closure_depth &&
                push!(owner.captured, ex)
        elseif ex isa Expr
            head, args = ex_parse(ex)
            head == :inert && return
            if head == :quote
                foreach_quote_interpolation(a -> references(a, scope), ex)
                return
            end
            current = get(owners, ex, scope)
            has_named_head =
                head in (:function, :(=)) && !isempty(args) && has_function_head(args[1])
            if (head in (:function, :(->)) || (head == :(=) && has_named_head)) &&
               length(args) == 2
                for (value, site) in get(default_scopes, ex, ())
                    references(value, site)
                end
                references(args[2], get(owners, args[2], current))
            elseif head == :let && length(args) == 2
                bindings = filter(
                    b -> !(b isa LineNumberNode),
                    ex_isexpr(args[1], :block) ? ex_args(args[1]) : [args[1]]
                )
                rhs_scopes = get(() -> fill(current, length(bindings)), let_scopes, ex)
                for (binding, rhs_scope) in zip(bindings, rhs_scopes)
                    if call_let_method(binding)
                        references(binding, rhs_scope)
                    elseif ex_isexpr(binding, :(=))
                        references(ex_args(binding)[2], rhs_scope)
                    end
                end
                references(args[2], get(owners, args[2], current))
            else
                foreach(a -> references(a, current), args)
            end
        end
    end
    references(st, root)
    owners
end

# Only syntax with no user evaluation is inert. In particular, names, tuples
# containing names, type assertions, splats and calls are not literal operands.
call_inert_operand(x) =
    x isa QuoteNode ||
    x isa Union{Nothing, Number, String, Char, Bool} ||
    (x isa Expr && ex_head(x) == :tuple && all(call_inert_operand, ex_args(x))) ||
    (x isa Expr && ex_head(x) == :parameters && isempty(ex_args(x)))

function call_scope_error(param, reason)
    ArgumentError(
        "Cannot preserve callee evaluation for $(param.original_full_expr): $reason. " *
        "Pass the complete expanded enclosing lexical program with call_scope=:complete; " *
        "do not insert the result into a new outer capture or omit enclosing bindings."
    )
end

"""
Rejection reason for a call whose enclosing scope `reason` made unsafe: the first
blocking construct and how to avoid it.
"""
function unsafe_scope_reason(reason)
    message = "unsupported binding or expansion construct in enclosing scope"
    isnothing(reason) && return message
    advice =
        startswith(reason, "macro call") ?
        "pass the program after macroexpand, or remove the macro call" :
        "remove that construct or move the call out of its scope"
    "$message (first: $reason); $advice"
end

"""
Native callee read order of this runtime series, or `nothing` without a proof.

Julia 1.10 reads an uncaptured local or global callee after its operands; the
1.11 to 1.14 series read it before them. Each series was checked by the call
evaluation-order tests (1.10.12, 1.11.9, 1.12.7, 1.13.1, 1.13.3 and the
1.14.0-alpha2 prerelease).
"""
function call_timing_profile()
    v"1.10-" <= VERSION < v"1.11-" && return :late_uncaptured
    v"1.11-" <= VERSION < v"1.15-" && return :early
    nothing
end

call_timing_supported() = !isnothing(call_timing_profile())

"""
Call frame timing of `param`; `scope()` returns its lexical scope and is called
only when the call's syntax alone does not decide the timing.
"""
function call_frame_timing(param, scope, declaration)
    callee, args = call_parts(param.original_full_expr)
    all(call_inert_operand, args) && return :early
    call_timing_supported() ||
        throw(call_scope_error(param, "runtime $VERSION has no supported timing proof"))
    # These expressions evaluate a target value in native callee position before
    # operand evaluation, independently of outer slot/Box/global classification.
    # A type application `T{...}` lowers to a `Core.apply_type` call and a type
    # assertion `x::T` to a `typeassert` call; the frame keeps their syntax.
    ex_head(callee) in (:call, :ref, :., :curly) && return :early
    ex_isexpr(callee, :(::)) && length(ex_args(callee)) == 2 && return :early
    declaration == :complete || throw(call_scope_error(param, "unknown enclosing scope"))
    callee isa Union{Symbol, GlobalRef} ||
        throw(call_scope_error(param, "unsupported callee syntax"))
    scope = scope()
    owner = callee isa Symbol ? call_binding_owner(scope, callee) : nothing
    current = scope
    while !isnothing(current)
        current.unsafe && throw(
            call_scope_error(
                param,
                current.struct_body ?
                "calls inside a struct definition, including inner constructors, are not analyzed" :
                unsafe_scope_reason(current.unsafe_reason)
            )
        )
        current = current.parent
    end
    call_timing_profile() === :early && return :early
    # Preserve native keyword/apply-iterate syntax. Keyword lowering can read an
    # unboxed local after positional operands even on 1.13; it must not be forced
    # through the positional-only pack below. Empty keywords use plain dispatch.
    any(a -> ex_isexpr(a, :parameters) && !isempty(ex_args(a)), args) && return :early
    # Inline keywords `f(a = 1)` are keyword syntax as well; packed as positional
    # operands they would become named tuple elements.
    any(a -> ex_isexpr(a, :kw), args) && return :early
    any(a -> ex_isexpr(a, :(...)), args) && return :early
    !isnothing(owner) && callee in owner.captured ? :early : :late
end

"""
Distinct `(owner, callee)` pairs of the uncaptured local callees that unframed
source calls read, for constant-time membership checks.
"""
const CallUnframedReads = Set{Tuple{CallLexicalScope, Symbol}}

function call_source_unframed(st, owners)
    reads = CallUnframedReads()
    function visit(ex)
        ex isa Expr || return
        head, args = ex_parse(ex)
        if head == :quote
            foreach_quote_interpolation(visit, ex)
            return
        end
        haskey(owners, ex) || return # signatures are declarations, not invocations
        head == :inert && return
        if head == :call &&
           !isempty(args) &&
           args[1] isa Symbol &&
           !(Meta.isexpr(ex, :aj) && need_preresolveargs(ex.args[1])) &&
           !all(call_inert_operand, args[2:end])
            owner = call_binding_owner(owners[ex], args[1])
            if !isnothing(owner) && !(args[1] in owner.captured)
                push!(reads, (owner, args[1]))
            end
        end
        if head in (:let, :for) && length(args) == 2
            # Method bindings have their own closure; value bindings only own
            # their right-hand sides.
            bindings = ex_isexpr(args[1], :block) ? ex_args(args[1]) : [args[1]]
            for binding in bindings
                if head == :let && call_let_method(binding)
                    visit(binding)
                elseif ex_isexpr(binding, :(=))
                    visit(ex_args(binding)[2])
                end
            end
            visit(args[2])
            return
        end
        foreach(visit, args)
    end
    visit(st)
    reads
end

"""
Names that the unframed calls of `st` may read as their callee, found without the
scope analysis: the Symbol callees of every call with an operand that is not inert,
except the calls framed by their own Advice. `call_source_unframed` records only
pairs whose name is in this set.
"""
function call_unframed_callee_names(st)
    names = Set{Symbol}()
    function visit(ex::Expr)
        raw = ex.args
        wrapped = ex.head === :aj
        if (wrapped ? raw[2] : ex.head) === :call &&
           !(wrapped && need_preresolveargs(raw[1]))
            callee = nothing
            started = false
            inert = true
            for i = (wrapped ? 3 : 1):length(raw)
                a = raw[i]
                a isa AJNodeType && continue
                if !started
                    callee, started = a, true
                elseif inert && !call_inert_operand(a)
                    inert = false
                end
            end
            callee isa Symbol && !inert && push!(names, callee)
        end
        for a in raw
            a isa Expr && visit(a)
        end
    end
    st isa Expr && visit(st)
    names
end

"""
Whether the capture audit must analyze the names of `generated` when it refuses only
a free name read by an unframed call or an unanalyzed construct (`:complete` input, or
a joinpoint that is not a call). `callees` holds every name that an unframed call may
read (`call_unframed_callee_names`). Code without such a name, without a macro call,
`eval` or `include`, and without a malformed node that the analysis would fail on is
accepted by the audit, so it is not analyzed.
"""
function generated_audit_needed(generated, callees)
    generated isa Symbol && return generated in callees || generated in (:eval, :include)
    generated isa Expr || return false
    head = generated.head
    head in (:macrocall, :aj) && return true
    isempty(generated.args) && head in (:(::), :where, :call, :filter) && return true
    for a in generated.args
        generated_audit_needed(a, callees) && return true
    end
    false
end

"""
Whether `audit_call_generated` may refuse `generated`, so that it must run. Fragment
input at a call refuses any free name; otherwise only code that
`generated_audit_needed` finds can be refused. `callees()` returns the names unframed
calls may read (`call_unframed_callee_names`).
"""
audit_may_refuse(generated, declaration, callees; call = true) =
    call && declaration == :fragment || generated_audit_needed(generated, callees())

"""
Binding-aware names of generated Advice code.

`free` lists, in first-occurrence order, each name resolved in the scope the code
is inserted into: reads and assignments that no generated scope binds, including
declarations and definitions at the generated top level, which share that scope.
`bound` holds the names generated scopes bind themselves: callback, nested
closure, destructured and keyword parameters, `local` names, and `let`, `for`
and comprehension variables. A name declared `global` resolves to a module
global and is in neither. `unsupported` lists, in order, the heads outside the
plain callback grammar that fragment input accepts, with `:signature` for a
parameter other than a plain name. `unanalyzed` lists the constructs (macro
calls, `eval`, `include`) whose bindings no source analysis sees. Other scope
constructs are walked in their enclosing scope, so their names stay free.
"""
struct GeneratedNames
    free::Vector{Symbol}
    bound::Set{Symbol}
    unsupported::Vector{Symbol}
    unanalyzed::Vector{Symbol}
end

const FRAGMENT_GENERATED_HEADS = (
    :call,
    :tuple,
    :block,
    :(=),
    :return,
    :if,
    :&&,
    :||,
    :ref,
    :.,
    :kw,
    :parameters,
    :function,
    :(->),
    :local
)

# These heads open no scope: their `local` and `global` declarations belong to
# the enclosing one.
const GENERATED_SCOPELESS_HEADS = (
    :block,
    :if,
    :elseif,
    :&&,
    :||,
    :(=),
    :return,
    :call,
    :tuple,
    :ref,
    :.,
    :kw,
    :parameters,
    :(::)
)

function generated_names(generated)
    free = Symbol[]
    seen_free = Set{Symbol}()
    bound = Set{Symbol}()
    unsupported = Symbol[]
    unanalyzed = Symbol[]
    note!(list, x) = (x in list || push!(list, x); nothing)
    function note_free!(name)
        if !(name in seen_free)
            push!(seen_free, name)
            push!(free, name)
        end
        nothing
    end
    # `locals` are the visible generated bindings, `globals` the visible names
    # declared `global`. `begin` and `end` inside indexing name no binding.
    resolve(name, locals, globals) =
        name in locals || name in globals || name in (:begin, :end) || note_free!(name)
    # Collect the names a parameter or binding target declares, and the types and
    # defaults it reads. False for a target outside these forms. A caller passing
    # `defaults = false` analyzes the default values itself, in their own scope.
    function target!(names, reads, ex; defaults = true)
        ex isa Symbol && return (push!(names, ex); true)
        ex isa Expr || return ex isa LineNumberNode
        head, args = ex_parse(ex)
        if head in (:tuple, :parameters)
            declared = true
            for a in args
                declared &= target!(names, reads, a; defaults)
            end
            declared
        elseif head == :(::) && length(args) == 1
            # An anonymous typed argument only reads its type.
            push!(reads, args[1])
            true
        elseif head in (:(::), :kw, :(=)) && length(args) == 2
            (head == :(::) || defaults) && push!(reads, args[2])
            target!(names, reads, args[1]; defaults)
        elseif head == :(...) && length(args) == 1
            target!(names, reads, args[1]; defaults)
        else
            push!(reads, ex)
            false
        end
    end
    function declarations!(locals, globals, ex)
        ex isa Expr || return
        head, args = ex_parse(ex)
        if head in (:local, :global)
            foreach(a -> call_declared_names!(head == :local ? locals : globals, a), args)
        elseif head in GENERATED_SCOPELESS_HEADS &&
               !(head == :(=) && !isempty(args) && !isnothing(get_function_head(args[1])))
            foreach(a -> declarations!(locals, globals, a), args)
        end
    end
    # A new scope binding `names` and the declarations of its `body`.
    function enter(locals, globals, names, body)
        declared = copy(names)
        declared_globals = Set{Symbol}()
        declarations!(declared, declared_globals, body)
        union!(bound, declared)
        (
            setdiff(union(locals, declared), declared_globals),
            setdiff(union(globals, declared_globals), declared)
        )
    end
    function assign(target, locals, globals)
        if target isa Symbol
            resolve(target, locals, globals)
        elseif ex_isexpr(target, :tuple) || ex_isexpr(target, :parameters)
            foreach(a -> assign(a, locals, globals), ex_args(target))
        elseif ex_isexpr(target, :(::)) && length(ex_args(target)) == 2
            assign(ex_args(target)[1], locals, globals)
            walk(ex_args(target)[2], locals, globals)
        elseif ex_isexpr(target, :(...)) && length(ex_args(target)) == 1
            assign(ex_args(target)[1], locals, globals)
        else
            walk(target, locals, globals) # fields and indices are read
        end
    end
    function closure(head, args, named, locals, globals)
        signature = args[1]
        reads = Any[]
        if !isnothing(named)
            # A definition assigns its name in the enclosing scope.
            if named[1] isa Symbol
                assign(named[1], locals, globals)
            else
                note!(unsupported, :signature)
                walk(named[1], locals, globals)
            end
            parameters = named[2]
        else
            parameters =
                lambda_arguments(head == :(->) ? signature : anonymous_signature(signature))
        end
        # Return types and `where` bounds are read where the closure is defined.
        while ex_head(signature) in (:(::), :where) && length(ex_args(signature)) >= 2
            append!(reads, ex_args(signature)[2:end])
            signature = ex_args(signature)[1]
        end
        names = Set{Symbol}()
        plain = true
        for p in parameters
            plain &= p isa Symbol
            plain &= target!(names, reads, p; defaults = false)
        end
        plain || note!(unsupported, :signature)
        foreach(r -> walk(r, locals, globals), reads)
        # As in the source analysis, a positional default sees the earlier positional
        # parameters and a keyword default all of them and the earlier keywords.
        visible = Set{Symbol}()
        for declaration in call_parameter_declarations(parameters)
            value = call_default_value(declaration)
            isnothing(value) || walk(value[1], enter(locals, globals, visible, nothing)...)
            binding = argument_declaration(
                declaration,
                DEFINITION_DEFAULT_HEADS;
                signature = true
            ).binding
            binding isa Symbol && push!(visible, binding)
        end
        walk(args[2], enter(locals, globals, names, args[2])...)
    end
    # Bind `target` after reading its types in `current`; return the new scope.
    function bind(target, current)
        names = Set{Symbol}()
        reads = Any[]
        target!(names, reads, target)
        foreach(r -> walk(r, current...), reads)
        enter(current..., names, nothing)
    end
    function walk(ex, locals, globals)
        ex isa Symbol && return resolve(ex, locals, globals)
        ex isa Expr || return
        head, args = ex_parse(ex)
        head == :inert && return
        if head == :quote
            foreach_quote_interpolation(a -> walk(a, locals, globals), ex)
            return
        end
        head in FRAGMENT_GENERATED_HEADS || note!(unsupported, head)
        # Runtime guards in rewritten inner code name the evaluating module only.
        if head == :macrocall &&
           (isempty(args) || args[1] != GlobalRef(Base, Symbol("@__MODULE__")))
            note!(unanalyzed, head)
        elseif head == :call && !isempty(args) && args[1] in (:eval, :include)
            note!(unanalyzed, args[1])
        end
        named =
            head in (:function, :(=)) && !isempty(args) ? get_function_head(args[1]) :
            nothing
        if head == :function && length(args) == 1
            assign(args[1], locals, globals)
        elseif (head in (:function, :(->)) || !isnothing(named)) && length(args) == 2
            closure(head, args, named, locals, globals)
        elseif head in (:let, :for) && length(args) == 2
            # Each binding opens a scope nested in the previous one, and is bound
            # after its right-hand side or iterator is read.
            current = (locals, globals)
            bindings = ex_isexpr(args[1], :block) ? ex_args(args[1]) : [args[1]]
            for binding in bindings
                binding isa LineNumberNode && continue
                if ex_isexpr(binding, :(=)) &&
                   length(ex_args(binding)) == 2 &&
                   isnothing(get_function_head(ex_args(binding)[1]))
                    target, value = ex_args(binding)
                    walk(value, current...)
                    if head == :for && ex_isexpr(target, :outer)
                        # An `outer` loop variable is the enclosing binding.
                        foreach(a -> assign(a, current...), ex_args(target))
                    else
                        current = bind(target, current)
                    end
                elseif head == :let && !ex_isexpr(binding, :(=))
                    current = bind(binding, current)
                else
                    walk(binding, current...)
                end
            end
            walk(args[2], enter(current..., Set{Symbol}(), args[2])...)
        elseif head == :while && length(args) == 2
            walk(args[1], locals, globals)
            walk(args[2], enter(locals, globals, Set{Symbol}(), args[2])...)
        elseif head == :generator && length(args) >= 2
            # Iterators are read outside; the variables bind the body and filter.
            ranges = args[2:end]
            condition = nothing
            if length(ranges) == 1 && ex_isexpr(ranges[1], :filter)
                condition = first(ex_args(ranges[1]))
                ranges = ex_args(ranges[1])[2:end]
            end
            names = Set{Symbol}()
            reads = Any[]
            for range in ranges
                if ex_isexpr(range, :(=)) && length(ex_args(range)) == 2
                    walk(ex_args(range)[2], locals, globals)
                    target!(names, reads, ex_args(range)[1])
                else
                    walk(range, locals, globals)
                end
            end
            foreach(r -> walk(r, locals, globals), reads)
            inner = enter(locals, globals, names, args[1])
            walk(condition, inner...)
            walk(args[1], inner...)
        elseif head in (:local, :global)
            # Declarations were bound when their scope was entered; at the
            # generated top level they share the insertion scope.
            for a in args
                if ex_head(a) in (:function, :(=)) &&
                   !isempty(ex_args(a)) &&
                   !isnothing(get_function_head(ex_args(a)[1]))
                    walk(a, locals, globals)
                    continue
                end
                names = Set{Symbol}()
                reads = Any[]
                target!(names, reads, a)
                foreach(r -> walk(r, locals, globals), reads)
                foreach(n -> resolve(n, locals, globals), names)
            end
        elseif head == :(=) && length(args) == 2
            walk(args[2], locals, globals)
            assign(args[1], locals, globals)
        elseif head in (:tuple, :kw)
            # Named-tuple fields and keyword arguments name no binding.
            for a in (head == :kw && length(args) == 2 ? args[2:2] : args)
                field =
                    head == :tuple &&
                    ex_isexpr(a, :(=)) &&
                    length(ex_args(a)) == 2 &&
                    ex_args(a)[1] isa Symbol
                walk(field ? ex_args(a)[2] : a, locals, globals)
            end
        else
            foreach(a -> walk(a, locals, globals), args)
        end
    end
    walk(generated, Set{Symbol}(), Set{Symbol}())
    GeneratedNames(free, bound, unsupported, unanalyzed)
end

"""Whether `owner` is `scope` or one of its enclosing scopes."""
function call_scope_encloses(owner, scope)
    while !isnothing(scope)
        scope === owner && return true
        scope = scope.parent
    end
    false
end

"""
Audit generated closure Advice at `param`. `context()` returns the joinpoint's
lexical scope and the unframed source reads, or `nothing` when the position has no
analyzed scope; it is called only for code with free names or unanalyzed constructs.

With `call = false` the joinpoint is not a call: no frame of its own reads a callee,
so only a capture of a binding that an unframed call reads is refused, under either
`declaration`. Its free helper names are otherwise accepted, as before the audit.
"""
function audit_call_generated(generated, param, declaration, context; call = true)
    names = generated_names(generated)
    if call && declaration == :fragment
        # Fragment input has no enclosing bindings to compare, so any name resolved
        # in the insertion scope could capture an unseen local.
        if !isempty(names.unsupported)
            head = first(names.unsupported)
            throw(
                call_scope_error(
                    param,
                    head == :signature ?
                    "fragment Advice requires plain callback parameters" :
                    "fragment Advice has unsupported generated syntax $head"
                )
            )
        end
        isempty(names.free) || throw(
            call_scope_error(
                param,
                "fragment Advice has an unbound generated name $(first(names.free)) that could capture unseen locals; use GlobalRef for external helpers and explicit local declarations for temporaries, embed the value with interpolation such as \$$(first(names.free)), or weave the complete program with call_scope=:complete"
            )
        )
    end
    unanalyzed_error() = call_scope_error(
        param,
        "generated Advice contains an unanalyzed binding/expansion construct"
    )
    call && !isempty(names.unanalyzed) && throw(unanalyzed_error())
    isempty(names.free) && isempty(names.unanalyzed) && return nothing
    found = context()
    isnothing(found) && return nothing
    scope, unframed = found
    # An unanalyzed construct can capture any binding visible from its scope.
    if !call &&
       !isempty(names.unanalyzed) &&
       any(((owner, _),) -> call_scope_encloses(owner, scope), unframed)
        throw(unanalyzed_error())
    end
    for name in names.free
        owner = call_binding_owner(scope, name)
        if !isnothing(owner) && (owner, name) in unframed
            throw(
                call_scope_error(
                    param,
                    "generated Advice may capture $name and change an unframed or unseen native call; bind helpers with GlobalRef or include and frame the affected calls"
                )
            )
        end
    end
    nothing
end

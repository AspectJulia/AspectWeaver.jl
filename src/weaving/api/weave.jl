"""Parse a source file, registered with `include_dependency` as `include` registers
it, so a precompiled package is invalidated when the file changes."""
function read_source(path::AbstractString)
    path = abspath(path)
    ast = Meta.parseall(read(path, String); filename = path)
    Base.include_dependency(path)
    ast
end
register(ex, scope::Module = Main) = Core.eval(scope, ex)

function source_directory(file)
    name = isnothing(file) ? "none" : string(file)
    name == "none" || startswith(name, "REPL[") ? pwd() : dirname(abspath(name))
end

"""Flatten nested `:block` and `:toplevel` statements. With `value=true`, a final
empty block that decides the value of a nonempty `ex` leaves a `nothing` statement."""
# Syntax that opens a scope of its own; a `local` inside it does not span the block.
const SCOPE_HEADS = (
    :function,
    :->,
    :let,
    :for,
    :while,
    :try,
    :do,
    :macro,
    :module,
    :baremodule,
    :struct,
    :quote,
    :inert,
    :generator,
    :comprehension
)

# The first value of a `let` or the first iterator of a `for` runs before any of its
# scopes opens. Later values, type annotations and short method bodies belong to
# scopes opened by their bindings.
function outer_binding_value(bindings)
    if ex_isexpr(bindings, :block)
        declared = ex_args(bindings)
        first = findfirst(a -> !(a isa LineNumberNode), declared)
        isnothing(first) && return nothing
        bindings = declared[first]
    end
    args = ex_args(bindings)
    ex_isexpr(bindings, :(=)) && length(args) == 2 && !has_function_head(args[1]) ?
    args[2] : nothing
end

"""Whether `ex` declares a `local` in the scope of the block that holds it: directly,
inside non-scoping syntax such as `if`, a nested `begin` or a macro call, or in the
part of a `let`, `while` or `for` that runs before the construct opens its scope."""
function declares_local(ex, cache::Union{Nothing, IdDict{Expr, Bool}} = nothing)
    ex isa Expr || return false
    function compute()
        head, args = ex_parse(ex)
        length(args) == 2 &&
            head in (:let, :for) &&
            return declares_local(outer_binding_value(args[1]), cache)
        length(args) == 2 && head == :while && return declares_local(args[1], cache)
        head == :local ||
            !(head in SCOPE_HEADS) &&
            !(head == :(=) && has_function_head(args[1])) &&
            any(a -> declares_local(a, cache), args)
    end
    isnothing(cache) ? compute() : get!(compute, cache, ex)
end

function top_statements(ex; value::Bool = false, root::Bool = false)
    ex isa Expr && ex.head in (:block, :toplevel) || return Any[ex]
    result = Any[]
    local_cache = IdDict{Expr, Bool}()
    function append_statement(node, root = false)
        # A tagged block (`@attr t begin ... end`) stays one statement: its tag nodes
        # are not statements, and the tag belongs to the whole block. A nested block
        # that declares a `local` stays one too, since the declaration spans the
        # block; the input itself is always a sequence of top-level statements. A
        # runtime include's block is one statement, the include call.
        if node isa Expr &&
           node.head in (:block, :toplevel) &&
           !is_static_include(node) &&
           !any(
               a ->
                   a isa AJNodeType ||
                   !root && node.head == :block && declares_local(a, local_cache),
               node.args
           )
            foreach(append_statement, node.args)
        else
            push!(result, node)
        end
    end
    append_statement(ex, root)
    value &&
        empty_tail(ex) &&
        any(a -> !(a isa LineNumberNode), result) &&
        push!(result, nothing)
    result
end

function empty_tail(node)
    node isa Expr && node.head in (:block, :toplevel) && !is_static_include(node) ||
        return false
    i = findlast(a -> !(a isa LineNumberNode), node.args)
    isnothing(i) || empty_tail(node.args[i])
end

"""Whether `ex` is the parser's `Core.@doc` annotation of a module. The annotation
documents that module itself, so preservation and renaming see through it."""
is_documented_module(ex) =
    ex_isexpr(ex, :macrocall, 4) &&
    is_base_macro(ex.args[1], Symbol("@doc"), (Core, Base)) &&
    Meta.isexpr(ex.args[4], :module)

"""Transform an AST without registering or executing its program.

`call_scope=:fragment` permits contextual call frames only when their evaluation
order is independent of unseen bindings. `call_scope=:complete` declares a
complete expanded lexical program rooted at top level, including all original
assignments and captures. The caller owns this completeness assertion: omitted
outer locals and later insertion into new captures cannot be detected. Unsupported
affected calls throw with `strict=true`. With `strict=false`, the Advice and
control-flow entries that need their call frame are left out, each with a located
`:unsupported` diagnostic. The same holds for an Aspect's Advice at a call whose
generated Advice the capture audit rejects; its generator still runs once. Advice is
never silently dropped.

`expect_matches`, a `Dict`, vector or tuple of `name => count` pairs, declares how many
occurrences each named Aspect statically selects in this input (the diagnostics'
`selected_count`), as a nonnegative integer or a nonempty range. The count is checked
after every selection and before any Advice generator runs; outside it, the weave throws
an `ArgumentError` naming the Aspect, the expectation and the count, also with
`strict=false`. Unknown or repeated names are errors. Without it, the weave is unchanged.
Introductions are applied before the check and are not undone.

`max_output_nodes`, a positive integer, limits the `Expr` occurrences of the woven code:
an object at several positions counts at each, and `:line` metadata does not count. Each
Advice layer is counted as it is built, after its Rewrite generator ran and before the
next layer runs, and the returned output is counted at the end; counting stops above the
limit. Over it, the weave throws an `ArgumentError` and records an `:output_limit`
diagnostic naming the position, layer and Aspect, also with `strict=false`. Generators run
once as without a limit, and their effects are not undone. Without it, the weave is
unchanged.
"""
function weave(
    ex,
    aspects = Aspect[];
    config::AspConfig = AspConfig(),
    dir::AbstractString = pwd(),
    sym_prefix::Symbol = gensym(:aspect),
    strict::Bool = config.strict,
    diagnostics::Union{Nothing, Vector{WeaveDiagnostic}} = nothing,
    precedence = Pair{Symbol, Symbol}[],
    introductions = Introduction[],
    preserve_source::Bool = false,
    call_scope::Symbol = :fragment,
    expect_matches = nothing,
    max_output_nodes = nothing,
    introduction_context = nothing,
    _inspection = nothing,
    _prepared = nothing,
    _selection_index = nothing,
    _selection_queries = nothing,
    _order = nothing,
    _toplevel::Bool = true
)
    context = DiagnosticContext(
        isnothing(diagnostics) ? WeaveDiagnostic[] : diagnostics,
        strict,
        isnothing(diagnostics),
        nothing
    )
    local order, expectations, max_nodes
    try
        ex isa Expr || throw(ArgumentError("weave requires an Expr input"))
        checked_call_scope(call_scope)
        aspects isa AbstractVector{Aspect} ||
            throw(ArgumentError("weave requires an AbstractVector{Aspect}"))
        aspects isa Vector{Aspect} || (aspects = aspect_vector(aspects))
        validate_introductions(introductions)
        introductions isa Vector || (introductions = introduction_vector(introductions))
        # A caller that built and validated this configuration itself passes its order.
        order = isnothing(_order) ? aspect_order(aspects, precedence) : _order
        expectations = expected_matches(expect_matches, aspects)
        max_nodes = checked_max_output_nodes(max_output_nodes)
        isvalid(config) || throw(
            ArgumentError(
                "preserve_module requires a nonempty newname_prefix or newname_suffix"
            )
        )
    catch err
        record_issue!(context, :invalid_input, err)
        rethrow()
    end

    # The name a top-level module statement declares, or `nothing`.
    top_module_name(ex) =
        Meta.isexpr(ex, :module) ? ex.args[2+module_args_offset(ex.args)] :
        is_documented_module(ex) ? top_module_name(ex.args[4]) : nothing
    function map_modules(f, raw, woven = raw)
        if !isnothing(top_module_name(raw))
            return f(raw, woven)
        elseif ex_head(raw) in (:block, :toplevel)
            source = ex_args(raw)
            target = ex_args(woven)
            ex_head(raw) == ex_head(woven) && length(source) == length(target) ||
                throw(ArgumentError("weave changed nested module source slots"))
            return Expr(
                ex_head(woven),
                map((r, w) -> map_modules(f, r, w), source, target)...
            )
        end
        woven
    end
    # A renamed module would silently replace a module of the same name.
    function check_module_renames(statements, config)
        names = Set{Symbol}()
        for statement in statements
            map_modules(statement) do raw, woven
                push!(names, top_module_name(raw))
                woven
            end
        end
        for name in names
            renamed = newmodulename(name, config)
            # An empty prefix and suffix keep the name, which replaces nothing.
            renamed == name && continue
            renamed in names && throw(
                ArgumentError(
                    "renaming module $name to $renamed collides with the module $renamed of the same input"
                )
            )
        end
    end
    function rename_module(ex)
        if Meta.isexpr(ex, :module)
            o = module_args_offset(ex.args)
            Expr(
                :module,
                ex.args[1:(1+o)]...,
                newmodulename(ex.args[2+o], config),
                ex.args[(3+o):end]...
            )
        elseif is_documented_module(ex)
            # The renamed module keeps its docstring, as a renamed plain module keeps
            # its body.
            Expr(:macrocall, ex.args[1:3]..., rename_module(ex.args[4]))
        elseif ex isa Expr && ex.head in (:block, :toplevel)
            rebuilt = Expr(ex.head)
            sizehint!(rebuilt.args, length(ex.args))
            for child in ex.args
                push!(rebuilt.args, rename_module(child))
            end
            rebuilt
        else
            ex
        end
    end

    @debug "Weaver Working Directory: $dir"
    # All mutations, including line-number removal, apply to this private copy.
    try
        prepared =
            isnothing(_prepared) ?
            pre_weave(
                dir,
                true;
                copy = true,
                expand_dot = config.expand_dot_macro,
                toplevel = _toplevel
            )(
                ex
            ) : _prepared
        original = top_statements(prepared; value = true, root = true)
        isnothing(_inspection) || _inspection.before(original)
        # Introductions that leave the input unchanged leave their selection index to
        # the Aspects. A preview observer reads its own XML index.
        shared =
            isnothing(_inspection) &&
            isnothing(introduction_context) &&
            !isempty(introductions) &&
            !isempty(aspects) ? SharedSelection(aspects) : nothing
        introduced = introduce(
            original,
            introductions;
            collision_context = introduction_context,
            # The preview observer also records planned introduction constructors.
            observer = isnothing(_inspection) ? nothing : _inspection.selection,
            shared
        )
        input = Expr(:toplevel, introduced...)
        reused = !isnothing(shared) && introduced === original && !isnothing(shared.index)
        isnothing(_inspection) || _inspection.input(input)
        # After the observer: inspection results show the input without this marker.
        _toplevel && mark_global_typed_assignments!(input)
        sites = Ref{Any}(nothing)
        selected = weaver(
            aspects;
            context,
            order,
            selection_observer = isnothing(_inspection) ? nothing : _inspection.selection,
            selection_index = isempty(introductions) ? _selection_index :
                              reused ? shared.index : nothing,
            selection_queries = isempty(introductions) ? _selection_queries :
                                reused ? shared.queries : nothing,
            success_records = !isnothing(diagnostics),
            reuse_input = true,
            emit_sites = sites,
            call_scope,
            expect_matches = expectations
        )(
            input
        )
        isnothing(_inspection) || _inspection.emit()
        emitted =
            selected === input ? input :
            emit(
                selected,
                sym_prefix;
                call_scope,
                on_error = (kind, err; fields...) ->
                    record_issue!(context, kind, err; fields...),
                generator_site = (aiset, layer) ->
                    generator_site(sites[], aspects, aiset, layer),
                on_rejected_hit = strict ? nothing :
                                  (err, aiset, layer) ->
                    rejected_hit!(context, sites[], aspects, aiset, layer, err),
                max_nodes
            )
        processed = post_weave()(emitted)
        length(original) == length(processed.args) ||
            throw(ArgumentError("weave changed top-level source slot count"))
        result = Any[]
        # Without a prefix or suffix, module names are unchanged.
        renames = !isnothing(config.newname_prefix) || !isnothing(config.newname_suffix)
        renames && check_module_renames(original, config)
        for i in eachindex(original)
            raw, woven = original[i], processed.args[i]
            woven = if config.preserve_module
                map_modules(raw, woven) do module_source, module_woven
                    Expr(:block, sanitized_copy(module_source), rename_module(module_woven))
                end
            elseif renames
                rename_module(woven)
            else
                woven
            end
            append!(result, top_statements(woven; value = i == lastindex(original)))
        end
        output = Expr(:toplevel, result...)
        if !config.preserve_linenumbernodes && !preserve_source
            strip_linenums!(output)
            filter!(!is_line_metadata, output.args)
        end
        check_output_size(context, output, max_nodes)
        if config.debug_print_generated_syntax_tree
            @info "Generated Code" code=output
        end
        output
    catch err
        recorded_last(context, err) || record_issue!(context, :internal_error, err)
        rethrow()
    end
end

export setupasp, check_registration, weave, @setupasp, @weave

function weaving_macro_options(args, allowed)
    options = Pair{Symbol, Any}[]
    for arg in args
        arg isa Expr &&
        arg.head == :(=) &&
        length(arg.args) == 2 &&
        arg.args[1] isa Symbol ||
            throw(ArgumentError("weaving macro options must be name=value assignments"))
        key = arg.args[1]
        key in allowed || throw(ArgumentError("unsupported weaving macro option: $key"))
        any(option -> first(option) == key, options) &&
            throw(ArgumentError("duplicate weaving macro option: $key"))
        push!(options, key => arg.args[2])
    end
    options
end

# A block is valid in a function body too; a module body stays a top-level form.
weaving_macro_result(input, output) =
    Meta.isexpr(input, :module) || is_documented_module(input) ? output :
    Expr(:block, output.args...)

macro setupasp(aspects, args...)
    options =
        weaving_macro_options(args, (:config, :sym_prefix, :precedence, :introductions))
    keywords = Expr(
        :parameters,
        Expr(:kw, :scope, QuoteNode(__module__)),
        [Expr(:kw, key, value) for (key, value) in options]...
    )
    esc(Expr(:call, GlobalRef(@__MODULE__, :setupasp), keywords, aspects))
end

macro weave(aspects, args...)
    isempty(args) &&
        throw(ArgumentError("@weave requires aspects followed by an Expr body"))
    body = last(args)
    body isa Expr || throw(ArgumentError("@weave requires an Expr body"))
    options = weaving_macro_options(
        args[1:(end-1)],
        (
            :config,
            :dir,
            :sym_prefix,
            :strict,
            :diagnostics,
            :precedence,
            :introductions,
            :call_scope
        )
    )
    # Evaluate only the explicit transformation inputs, in their written order.
    # The program itself is returned to Julia in its original caller scope.
    selected = Core.eval(__module__, aspects)
    values =
        Pair{Symbol, Any}[key => Core.eval(__module__, value) for (key, value) in options]
    any(option -> first(option) == :dir, values) ||
        push!(values, :dir => source_directory(__source__.file))
    # The result is evaluated as a block, not as top-level statements, so the body is
    # woven as one statement of a sequence: a block that declares a `local` stays one
    # block. The macro cannot tell a top-level position from a function body, so a
    # literal `include` in the body is never expanded in place; it runs as `include`
    # runs it, at run time in the module's global scope, with the child woven.
    input = Meta.isexpr(body, :block) ? Expr(:toplevel, body) : body
    output = Base.invokelatest(weave, input, selected; values..., _toplevel = false)
    esc(weaving_macro_result(body, output))
end

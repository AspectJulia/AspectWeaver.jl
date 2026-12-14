export AspConfig

struct AspConfig
    preserve_module::Bool
    newname_prefix::Union{Nothing, Symbol}
    newname_suffix::Union{Nothing, Symbol}
    preserve_linenumbernodes::Bool
    toolsetname_header::Symbol
    debug_print_generated_syntax_tree::Bool
    strict::Bool
    expand_dot_macro::Bool
    function AspConfig(;
        preserve_module::Bool = false,
        newname_prefix::Union{Nothing, Symbol} = nothing,
        newname_suffix::Union{Nothing, Symbol} = nothing,
        preserve_linenumbernodes::Bool = false,
        toolsetname_header::Symbol = :asp,
        debug_print_generated_syntax_tree::Bool = false,
        strict::Bool = true,
        expand_dot_macro::Bool = false
    )
        new(
            preserve_module,
            newname_prefix,
            newname_suffix,
            preserve_linenumbernodes,
            toolsetname_header,
            debug_print_generated_syntax_tree,
            strict,
            expand_dot_macro
        )
    end
end

function isvalid(config::AspConfig)
    !config.preserve_module || any(
        x -> !isnothing(x) && !isempty(string(x)),
        (config.newname_prefix, config.newname_suffix)
    )
end

function newmodulename(base::Symbol, config::AspConfig)
    Symbol(
        (isnothing(config.newname_prefix) ? () : (config.newname_prefix,))...,
        base,
        (isnothing(config.newname_suffix) ? () : (config.newname_suffix,))...
    )
end

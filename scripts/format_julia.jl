# Usage: julia --startup-file=no --project=scripts/formatter scripts/format_julia.jl [--check]
# Instantiate scripts/formatter first. With no arguments, write the formatted files.
using JuliaFormatter
using TOML

const ROOT = normpath(joinpath(@__DIR__, ".."))

function julia_sources()
    files = [joinpath(ROOT, "docs", "make.jl")]
    for directory in ("src", "test", "benchmark", "scripts")
        for (base, _, names) in walkdir(joinpath(ROOT, directory))
            append!(
                files,
                [joinpath(base, name) for name in names if endswith(name, ".jl")]
            )
        end
    end
    return sort!(files)
end

# Line metadata changes when lines are reflowed. Preserve every other AST value,
# including string contents, QuoteNode payloads and quoted/macro expressions.
function syntax_value(node)
    if node isa Expr
        return Expr(
            node.head,
            (syntax_value(arg) for arg in node.args if !(arg isa LineNumberNode))...
        )
    elseif node isa QuoteNode
        return QuoteNode(syntax_value(node.value))
    end
    return node
end

function checked_syntax(text, file)
    tree = Meta.parseall(text; filename = file)
    function check(node)
        if node isa Expr
            node.head in (:error, :incomplete) && error("Invalid Julia syntax: " * file)
            foreach(check, node.args)
        elseif node isa QuoteNode
            check(node.value)
        end
    end
    check(tree)
    return syntax_value(tree)
end

function main(args)
    args in (String[], ["--check"]) || error("Usage: format_julia.jl [--check]")
    check_only = args == ["--check"]
    options = Dict(
        Symbol(key) => value for
        (key, value) in TOML.parsefile(joinpath(ROOT, ".JuliaFormatter.toml"))
    )
    outputs = Pair{String, String}[]
    for file in julia_sources()
        original = read(file, String)
        formatted = format_text(original; options...)
        isequal(checked_syntax(original, file), checked_syntax(formatted, file)) || error(
            "Formatting changes the AST (including literal contents): " *
            relpath(file, ROOT)
        )
        format_text(formatted; options...) == formatted ||
            error("Formatter is not idempotent: " * relpath(file, ROOT))
        original == formatted || push!(outputs, file => formatted)
    end
    # Preflight all files before any write so a semantic mismatch leaves sources intact.
    for (file, formatted) in outputs
        println(relpath(file, ROOT))
        check_only || write(file, formatted)
    end
    println(
        "AST parity and idempotence: ",
        length(julia_sources()),
        " files; changes: ",
        length(outputs)
    )
    return check_only && !isempty(outputs) ? 1 : 0
end

exit(main(ARGS))

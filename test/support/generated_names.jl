# Shared by test/ and benchmark/ comparisons of woven code: renames only generated
# internal names, so outputs that differ only by gensym numbers compare equal.
#
#   include(joinpath(<repo>, "test", "support", "generated_names.jl"))
#   names = GeneratedNames.Renamer(GeneratedNames.source_symbols(input))
#   GeneratedNames.rename(names, symbol)             # one Symbol
#   GeneratedNames.rename_generated(output, names)   # a copy of a tree
#   GeneratedNames.rename_text(names, text)          # printed text
#
# Rules:
# - A generated name is a Symbol made by `gensym` (`##tag#12`, `##12`, nested
#   `###tag#12#13`, derived `##tag#12#callee`) or by macro hygiene (`#12#x`), and
#   absent from the original source (`originals`). Every other Symbol is kept, also
#   one containing `#` (`var"tag#one"`, `var"x#1"`).
# - Only the decimal `#<digits>` segments of a generated name change. Each distinct
#   number gets `g<k>` in first-appearance order, one table per `Renamer`: a reused
#   binding keeps one name, distinct bindings keep distinct names, and names derived
#   from one prefix keep their shared part. Numbers in generated-looking source names
#   stay as they are.
# - Strings, numbers, characters, line nodes and every non-Symbol value are kept
#   exactly. Quoted Symbols follow the Symbol rule, so quoted source data
#   (`:(tag#one)`) is kept; a QuoteNode holding generated code is renamed like code.
#   A GlobalRef keeps its module.
# - Printed text (`rename_text`) is for output that is no longer a tree, such as an
#   error message or a rendered preview; rename a tree before printing it when you
#   can. Only a token of a generated form is renamed by the Symbol rule: one printed
#   as `var"..."` or standing alone (after a space, a backtick, a bracket). A string
#   literal (`"##tag#12"`, `"#12"`), quoted data printed as `Symbol("##tag#12")`, a
#   source name (`x#1`) and every other number are kept.
module GeneratedNames

const NUMBER = r"(?<=#)\d+(?=#|$)"
const GENERATED_FORM = r"^(##|#\d+#)"

"""Whether `name` has the form of a generated name (independent of the source)."""
function generated_form(name::Symbol)
    s = string(name)
    occursin(GENERATED_FORM, s) && occursin(NUMBER, s)
end

"""Every Symbol in a syntax tree, including quoted ones and GlobalRef names."""
function source_symbols(x, found = Set{Symbol}())
    if x isa Symbol
        push!(found, x)
    elseif x isa Expr
        foreach(a -> source_symbols(a, found), x.args)
    elseif x isa QuoteNode
        source_symbols(x.value, found)
    elseif x isa GlobalRef
        push!(found, x.name)
    elseif x isa Union{AbstractArray, Tuple}
        foreach(a -> source_symbols(a, found), x)
    end
    found
end

# A generated-looking token in text: `##tag#12...`, `##12`, `#12#x...`. It starts
# after `var"` or after a character that cannot continue a name or open a string.
const TOKEN_CHAR = raw"[^\s#\"'`()\[\]{},;:.]"
const GENERATED_TEXT = Regex(
    raw"(?:(?<=var\")|(?<![\w#!\"]))#(?:#+|\d+#)" *
    TOKEN_CHAR *
    "*(?:#" *
    TOKEN_CHAR *
    "*)*"
)

"""One consistent renaming table; `originals` are Symbols of the original source."""
struct Renamer
    numbers::Dict{String, String}
    originals::Set{Symbol}
    protected::Set{String}
end
function Renamer(originals::Set{Symbol} = Set{Symbol}())
    protected = Set{String}()
    for name in originals
        generated_form(name) || continue
        for m in eachmatch(NUMBER, string(name))
            push!(protected, m.match)
        end
    end
    Renamer(Dict{String, String}(), originals, protected)
end

"""`name` itself, or its generated numbers renamed by `r`'s table."""
function rename(r::Renamer, name::Symbol)
    (name in r.originals || !generated_form(name)) && return name
    Symbol(
        replace(
            string(name),
            NUMBER =>
                n ->
                    n in r.protected ? n :
                    get!(() -> "g" * string(length(r.numbers) + 1), r.numbers, n)
        )
    )
end

"""Copy of a tree with generated names renamed; every other value is kept."""
function rename_generated(x, r::Renamer = Renamer())
    if x isa Symbol
        rename(r, x)
    elseif x isa Expr
        Expr(x.head, Any[rename_generated(a, r) for a in x.args]...)
    elseif x isa QuoteNode
        QuoteNode(rename_generated(x.value, r))
    elseif x isa GlobalRef
        GlobalRef(x.mod, rename(r, x.name))
    elseif x isa Tuple
        map(a -> rename_generated(a, r), x)
    elseif x isa AbstractArray && !(x isa AbstractString)
        map(a -> rename_generated(a, r), x)
    else
        x
    end
end

"""`text` with each generated-looking token renamed by `r`'s table (see Rules)."""
rename_text(r::Renamer, text::AbstractString) =
    replace(text, GENERATED_TEXT => m -> string(rename(r, Symbol(m))))

"""Pairs a comparison must tell apart (`false`) or treat as equal (`true`)."""
function comparison_cases()
    g(n) = Symbol("##walk#", n)
    derived(n) = Symbol("##walk#", n, "#callee")
    nested(n, m) = Symbol("###walk#", n, "#", m)
    call(xs...) = Expr(:call, :f, xs...)
    [
        (
            "string literal",
            Expr(:call, :identity, "#123"),
            Expr(:call, :identity, "#456"),
            false
        ),
        ("gensym-like string", call("##walk#12"), call("##walk#34"), false),
        (
            "quoted Symbol",
            call(QuoteNode(Symbol("tag#one"))),
            call(QuoteNode(Symbol("tag#two"))),
            false
        ),
        ("source identifier", call(Symbol("x#1")), call(Symbol("x#2")), false),
        ("character", call('1'), call('2'), false),
        (
            "GlobalRef module",
            call(GlobalRef(Base, :identity)),
            call(GlobalRef(Core, :identity)),
            false
        ),
        ("reused vs distinct", call(g(12), g(12)), call(g(12), g(13)), false),
        (
            "generated numbers only",
            Expr(
                :block,
                Expr(:(=), g(12), 1),
                call(g(12), derived(12), nested(12, 13), QuoteNode(g(13))),
                GlobalRef(Main, g(14))
            ),
            Expr(
                :block,
                Expr(:(=), g(50), 1),
                call(g(50), derived(50), nested(50, 51), QuoteNode(g(51))),
                GlobalRef(Main, g(52))
            ),
            true
        ),
        ("hygiene names", call(Symbol("#12#x")), call(Symbol("#34#x")), true),
        ("bare gensym", call(Symbol("##12")), call(Symbol("##34")), true)
    ]
end

"""Printed-text pairs a text comparison must tell apart (`false`) or treat as equal
(`true`)."""
function text_comparison_cases()
    [
        ("string literal", "f(\"#123\")", "f(\"#456\")", false),
        ("gensym-like string", "f(\"##walk#12\")", "f(\"##walk#34\")", false),
        ("hygiene-like string", "f(\"#12#x\")", "f(\"#34#x\")", false),
        ("quoted Symbol", "f(Symbol(\"##walk#12\"))", "f(Symbol(\"##walk#34\"))", false),
        ("source identifier", "f(var\"x#1\")", "f(var\"x#2\")", false),
        ("number after a name", "f(x#1)", "f(x#2)", false),
        ("character", "f('1')", "f('2')", false),
        ("generated tag", "f(var\"##walk#12\")", "f(var\"##talk#12\")", false),
        (
            "reused vs distinct",
            "f(var\"##walk#12\", var\"##walk#12\")",
            "f(var\"##walk#12\", var\"##walk#13\")",
            false
        ),
        (
            "generated numbers only",
            "f(var\"##walk#12\", var\"##walk#12#callee\", var\"###walk#12#13\") " *
            "var\"#14#x\" var\"##15\" Main.var\"##Mod#16\".Box `##a#17` (##b#18)",
            "f(var\"##walk#50\", var\"##walk#50#callee\", var\"###walk#50#51\") " *
            "var\"#52#x\" var\"##53\" Main.var\"##Mod#54\".Box `##a#55` (##b#56)",
            true
        )
    ]
end

end # module GeneratedNames

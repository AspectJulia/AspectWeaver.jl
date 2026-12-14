export ArgumentSpec, AAny, VAAny, KAAny, KVAAny, AType, VAType, KAType, KVAType

"""Static argument syntax, shared by definition/call analysis and pointcut conditions."""
struct ArgumentSpec
    kind::Symbol
    symbol::Union{Nothing, Symbol}
    type
    isvariadic::Bool
    hasdefault::Bool
    expression
end

# Structural, so that conditions rebuilt from the same syntax are equal. Fields are
# data compared with `isequal`, as `hash` does: a `NaN` literal equals itself.
Base.:(==)(a::ArgumentSpec, b::ArgumentSpec) =
    a.kind === b.kind &&
    a.symbol === b.symbol &&
    isequal(a.type, b.type) &&
    a.isvariadic === b.isvariadic &&
    a.hasdefault === b.hasdefault &&
    isequal(a.expression, b.expression)
Base.hash(a::ArgumentSpec, h::UInt) = hash(
    (a.kind, a.symbol, a.type, a.isvariadic, a.hasdefault, a.expression),
    hash(ArgumentSpec, h)
)

# Keys stay injective: a backslash precedes each `\`, `(`, `)` and `,` inside a name,
# head or literal, so those characters delimit only structure. A leading `\:` marks an
# atom that would otherwise read as another kind: an Expr headed `quote` (a QuoteNode
# key) or a literal that is empty or starts with `s:` (a Symbol key).
function key_text(text::String)
    any(c -> c in "\\(),", text) || return text
    io = IOBuffer()
    write_key_text(io, text)
    String(take!(io))
end
function write_key_text(io::IO, text::String)
    any(c -> c in "\\(),", text) || return print(io, text)
    for c in text
        c in "\\()," && print(io, '\\')
        print(io, c)
    end
end
# A name without structural characters is written from the Symbol's own bytes. The
# characters are ASCII, so no byte of a multibyte UTF-8 character equals one of them.
function write_key_text(io::IO, x::Symbol)
    GC.@preserve x begin
        p = Base.unsafe_convert(Ptr{UInt8}, x)
        n = Int(ccall(:strlen, Csize_t, (Ptr{UInt8},), p))
        for i = 1:n
            b = unsafe_load(p, i)
            if b == UInt8('\\') || b == UInt8('(') || b == UInt8(')') || b == UInt8(',')
                return write_key_text(io, String(x))
            end
        end
        unsafe_write(io, p, n)
    end
    nothing
end
syntax_key(x::Symbol) = "s:" * key_text(String(x))
# Nested syntax writes into one buffer, so a deep annotation is not copied once per
# level. Atoms other than these call `syntax_key`, keeping methods added for them.
function syntax_key(x::Union{Expr, QuoteNode})
    io = IOBuffer()
    write_syntax_key(io, x)
    String(take!(io))
end
# A plain loop: an empty broadcast inferred its type at run time, and a generator
# closure compiled once per argument type.
function write_syntax_key(io::IO, x::Expr)
    x.head === :quote && print(io, "\\:")
    write_key_text(io, x.head)
    print(io, "(")
    separate = false
    for a in x.args
        a isa LineNumberNode && continue
        separate && print(io, ",")
        write_syntax_key(io, a)
        separate = true
    end
    print(io, ")")
end
function write_syntax_key(io::IO, x::QuoteNode)
    print(io, "quote(")
    write_syntax_key(io, x.value)
    print(io, ")")
end
function write_syntax_key(io::IO, x::Symbol)
    print(io, "s:")
    write_key_text(io, x)
end
write_syntax_key(io::IO, x) = print(io, syntax_key(x))
function syntax_key(x)
    text = key_text(repr(x))
    isempty(text) || startswith(text, "s:") ? "\\:" * text : text
end

# Keep native Int keys stable while distinguishing typed integer AST literals.
syntax_key(x::Signed) =
    x isa Int ? repr(x) : "i:" * key_text(string(typeof(x))) * ":" * repr(x)
function type_syntax(x::Type)
    # Only a bare type name survives as syntax; parameters and unions would be lost.
    # The wrapper check rejects `Tuple{}`, whose name `Tuple` would accept every tuple.
    # Function and closure types have generated names such as `#sin`, which are neither
    # the `typeof(sin)` users write nor a binding where runtime conditions resolve them.
    x isa DataType &&
        isempty(x.parameters) &&
        x === x.name.wrapper &&
        !startswith(String(nameof(x)), '#') &&
        return Symbol(nameof(x))
    throw(
        ArgumentError(
            "type condition $x has no single-name syntax; quote its annotation instead, e.g. AType(:(Vector{Int}))"
        )
    )
end
type_syntax(x) = x

function argument_condition(kind, type, symbol, variadic, default)
    isnothing(symbol) ||
        symbol isa Symbol ||
        throw(ArgumentError("argument name must be a Symbol or nothing"))
    ArgumentSpec(kind, symbol, type_syntax(type), variadic, default, nothing)
end

AAny(symbol = nothing; hasdefault = false) =
    argument_condition(:normal, nothing, symbol, false, hasdefault)
VAAny(symbol = nothing; hasdefault = false) =
    argument_condition(:normal, nothing, symbol, true, hasdefault)
KAAny(symbol; hasdefault = false) =
    argument_condition(:kw, nothing, symbol, false, hasdefault)
KVAAny(symbol; hasdefault = false) =
    argument_condition(:kw, nothing, symbol, true, hasdefault)
AType(type, symbol = nothing; hasdefault = false) =
    argument_condition(:normal, type, symbol, false, hasdefault)
VAType(type, symbol = nothing; hasdefault = false) =
    argument_condition(:normal, type, symbol, true, hasdefault)
KAType(type, symbol; hasdefault = false) =
    argument_condition(:kw, type, symbol, false, hasdefault)
KVAType(type, symbol; hasdefault = false) =
    argument_condition(:kw, type, symbol, true, hasdefault)

"""Heads spelling a parameter default in a definition: named signatures use `kw` and
anonymous ones use `=`. Only a parameter position gives `=` this meaning."""
const DEFINITION_DEFAULT_HEADS = (:kw, :(=))

"""Whether the parameter declaration `ex` of a definition has a default."""
definition_default(ex) = ex isa Expr && ex.head in DEFINITION_DEFAULT_HEADS

"""Base macros that annotate one argument declaration in a signature with how the method
specializes on it. Core defines its own bootstrap `@nospecialize`."""
const SIGNATURE_ANNOTATION_MACROS = (Symbol("@nospecialize"), Symbol("@specialize"))

"""Whether `ex` is a known specialization annotation of one declaration, such as
`@nospecialize(x::T)` or `Base.@specialize(x)`. A form with other operands, or another
macro, is not expanded and stays an unparsed declaration."""
function signature_annotation(ex)
    ex_isexpr(ex, :macrocall, 3) || return false
    ref = macro_reference(ex.args[1], Base, base_core_macro_qualifier)
    isnothing(ref) && return false
    owner, name = ref
    owner in (Base, Core) && name in SIGNATURE_ANNOTATION_MACROS && isdefined(owner, name)
end

"""
Split an argument declaration into its bound side, type annotation, and whether it
is variadic or has a default spelled by one of `default_heads`. The bound side is
`nothing` for an anonymous `::T`, and may be a destructuring tuple.

With `signature`, a specialization annotation (`signature_annotation`) around the
declaration, `@nospecialize(x = 1)`, or around its bound side, `@nospecialize(x) = 1`,
is unwrapped; `specialization` is that annotation, or `nothing`. Inside the annotation
a default is spelled `=`.
"""
function argument_declaration(ex, default_heads = (:kw,); signature = false)
    specialization = nothing
    if signature && signature_annotation(ex)
        specialization = ex
        ex = (ex::Expr).args[3]
    end
    # Inside an annotation `=` also spells a default. Testing it apart keeps
    # `default_heads` one type, so the tuple is not boxed.
    default =
        ex isa Expr &&
        (ex.head in default_heads || !isnothing(specialization) && ex.head === :(=))
    # Each matched form is an `Expr`; asserting it keeps the field reads static.
    default && (ex = (ex::Expr).args[1])
    if signature && isnothing(specialization) && signature_annotation(ex)
        specialization = ex
        ex = (ex::Expr).args[3]
    end
    variadic = Meta.isexpr(ex, :(...))
    variadic && (ex = (ex::Expr).args[1])
    annotation = nothing
    if Meta.isexpr(ex, :(::))
        declared = ex_args(ex)
        annotation = declared[end]
        ex = length(declared) == 2 ? declared[1] : nothing
    end
    # Declared field types: `(; ...)` would take the tuple type from the run-time values,
    # and a call that does not inline then builds that type with `apply_type`.
    DeclarationParts((ex, annotation, variadic, default, specialization))
end

"""The parts `argument_declaration` returns."""
const DeclarationParts = NamedTuple{
    (:binding, :annotation, :variadic, :default, :specialization),
    Tuple{Any, Any, Bool, Bool, Any}
}

function parse_argument(ex, kind; context = :definition)
    # Anonymous-function signatures spell defaults as `=` instead of `kw`. Only a
    # definition declares arguments, so only its annotations are unwrapped.
    definition = context == :definition
    parts = argument_declaration(
        ex,
        definition ? DEFINITION_DEFAULT_HEADS : (:kw,);
        signature = definition
    )
    parts.default && context == :call && (kind = :kw)
    # Narrowed once, so the constructor needs no conversion and inlines; Julia 1.10
    # otherwise called it and boxed the spec it returned.
    binding = parts.binding
    symbol = binding isa Symbol ? binding : nothing
    ArgumentSpec(kind, symbol, parts.annotation, parts.variadic, parts.default, ex)
end

"""
The child positions, as `ex_args` counts them, from the declaration of definition
argument `spec` to the right-hand side of its default, or `nothing` without one. The
declaration is `spec.expression` as `parse_argument` keeps it: `x = rhs` and
`@nospecialize(x) = rhs` have it at `(2,)`, `@nospecialize(x = rhs)` at `(3, 2)`.
"""
function default_value_path(spec::ArgumentSpec)
    spec.hasdefault || return nothing
    ex = spec.expression
    definition_default(ex) && return (2,)
    signature_annotation(ex) && definition_default(ex_args(ex)[3]) && return (3, 2)
    nothing
end

function parse_arguments(args; context = :definition)
    result = ArgumentSpec[]
    for arg in args
        if Meta.isexpr(arg, :parameters)
            for a in arg.args
                push!(result, parse_argument(a, :kw; context))
            end
        else
            push!(result, parse_argument(arg, :normal; context))
        end
    end
    result
end

validate_argument_kind(arg::ArgumentSpec) =
    arg.kind in (:normal, :kw) || throw(
        ArgumentError(
            "argument condition kind must be :normal or :kw, got $(repr(arg.kind))"
        )
    )

"""Evaluate helpers once, validate, and return a fresh vector in canonical order."""
function preprocess_argumenttype(args)
    applicable(iterate, args) ||
        throw(ArgumentError("args must be an iterable of argument conditions or nothing"))
    evaluated = [a isa Function ? a() : a for a in args]
    all(a -> a isa ArgumentSpec, evaluated) ||
        throw(ArgumentError("args must contain argument conditions"))
    foreach(validate_argument_kind, evaluated)
    # Positional conditions keep their order; the stable sort orders keywords by name.
    sort!(
        convert(Vector{ArgumentSpec}, evaluated);
        by = a -> a.kind == :kw ? (true, string(a.symbol)) : (false, "")
    )
end

# A typed vector holds no helpers to evaluate, so it is validated in place and only the
# canonical copy is built. Every kind is `:normal` or `:kw`, so `canonical_arguments`
# keeps each condition, positional ones in order and keywords stably sorted by name.
# Kept out of line, as the generic method is, so the factory still inlines into a
# caller that names the kind.
@noinline function preprocess_argumenttype(args::Vector{ArgumentSpec})
    foreach(validate_argument_kind, args)
    canonical_arguments(args)
end

function canonical_arguments(args)
    positional = filter(a -> a.kind == :normal, args)
    keywords = sort(filter(a -> a.kind == :kw, args); by = a -> string(a.symbol))
    [positional; keywords]
end

function canonical_arguments(args::Vector{ArgumentSpec})
    positional_count = count(a -> a.kind == :normal, args)
    keyword_count = count(a -> a.kind == :kw, args)
    result = Vector{ArgumentSpec}(undef, positional_count + keyword_count)
    positional_index = 1
    keyword_index = positional_count + 1
    for arg in args
        if arg.kind == :normal
            result[positional_index] = arg
            positional_index += 1
        elseif arg.kind == :kw
            result[keyword_index] = arg
            keyword_index += 1
        end
    end
    sort!(view(result, (positional_count+1):length(result)); by = a -> string(a.symbol))
    result
end

"""The explicit empty argument name, which differs from a missing name (`nothing`)."""
const EMPTY_NAME = Symbol("")

"""
One field `name` of an argument signature, written as the attribute `argN_<name>`.
`declared(spec, type_key)` is the value a declaration has, with `type_key` its
`signature_type_key`. `required(arg)` is the value a condition requires, or `nothing`
when the condition accepts any value. Values stay Symbols, Bools or Strings until a
route writes them with `field_text`.
"""
struct SignatureField{D, R}
    name::Symbol
    attribute::String
    declared::D
    required::R
end
SignatureField(name::Symbol, declared, required) =
    SignatureField(name, String(name), declared, required)

"""The `syntax_key` of a declared type annotation, or `""` without one."""
signature_type_key(spec::ArgumentSpec) = isnothing(spec.type) ? "" : syntax_key(spec.type)

"""
The signature fields, in the order the attributes list them. A missing name is
`nothing` and is written `""`, as an explicit empty name is, so `hasname` tells them
apart: a condition named `Symbol("")` also requires `hasname`, and a condition without
a name leaves both open. The kind is always required.
"""
const SIGNATURE_FIELDS = (
    kind = SignatureField(:kind, (spec, _) -> spec.kind, arg -> arg.kind),
    name = SignatureField(:name, (spec, _) -> spec.symbol, arg -> arg.symbol),
    hasname = SignatureField(
        :hasname,
        (spec, _) -> !isnothing(spec.symbol),
        arg -> arg.symbol === EMPTY_NAME ? true : nothing
    ),
    type = SignatureField(
        :type,
        (_, type_key) -> type_key,
        arg -> isnothing(arg.type) ? nothing : syntax_key(arg.type)
    ),
    variadic = SignatureField(
        :variadic,
        (spec, _) -> spec.isvariadic,
        arg -> arg.isvariadic
    ),
    default = SignatureField(:default, (spec, _) -> spec.hasdefault, arg -> arg.hasdefault)
)

"""The fields that a condition tests after its kind, in the order the tests apply.
`hasname` holds whenever `name` does: a declaration of a condition's name has a name."""
const CONDITION_FIELDS = (
    SIGNATURE_FIELDS.variadic,
    SIGNATURE_FIELDS.default,
    SIGNATURE_FIELDS.name,
    SIGNATURE_FIELDS.hasname,
    SIGNATURE_FIELDS.type
)

"""The fields of a keyword condition's name, the flags it requires of the declaration
it takes, and the fields that group alike keyword conditions; the type is counted per
group, and `hasname` follows from the name."""
const KEYWORD_NAME_FIELDS = (SIGNATURE_FIELDS.name, SIGNATURE_FIELDS.hasname)
const KEYWORD_FLAG_FIELDS = (SIGNATURE_FIELDS.variadic, SIGNATURE_FIELDS.default)
const KEYWORD_GROUP_FIELDS = (SIGNATURE_FIELDS.name, KEYWORD_FLAG_FIELDS...)

"""The attribute text of a field value; a missing name is the empty string."""
field_text(::Nothing) = ""
field_text(value::Union{Symbol, Bool}) = string(value)
field_text(value::String) = value

"""Whether declaration `spec` with type key `type_key` has the value that condition
`arg` requires in `field`."""
field_holds(field::SignatureField, arg, spec, type_key) = (
    required = field.required(arg);
    isnothing(required) || isequal(field.declared(spec, type_key), required)
)

"""The fields of a keyword declaration's record in the `_ajkeywords` attribute, in record
order. The name comes first and the type, the one field without a finite set of values,
last: a condition that leaves the type open tests a prefix of the record."""
const KEYWORD_RECORD_FIELDS = (
    SIGNATURE_FIELDS.name,
    SIGNATURE_FIELDS.variadic,
    SIGNATURE_FIELDS.default,
    SIGNATURE_FIELDS.type
)

"""Write field text with each `\\`, `|` and `;` replaced by `\\b`, `\\p` and `\\s`, so
the text has neither delimiter of a keyword record and distinct texts stay distinct."""
function write_record_text(io::IO, text::AbstractString)
    for c in text
        if c == '\\'
            print(io, "\\b")
        elseif c == '|'
            print(io, "\\p")
        elseif c == ';'
            print(io, "\\s")
        else
            print(io, c)
        end
    end
end

"""The `_ajkeywords` attribute of a signature, or `nothing` without keyword declarations:
`;`, then for each keyword declaration in order its `KEYWORD_RECORD_FIELDS`, each after
`|`, and a closing `;`, as in `;|timeout|false|true|s:Real;`. Each record therefore
starts with `;|` and ends with `;`, which no field text contains."""
function keyword_records(specs)
    any(s -> s.kind === :kw, specs) || return nothing
    io = IOBuffer()
    print(io, ';')
    for spec in specs
        spec.kind === :kw || continue
        type_key = signature_type_key(spec)
        foreach(KEYWORD_RECORD_FIELDS) do field
            print(io, '|')
            write_record_text(io, field_text(field.declared(spec, type_key)))
        end
        print(io, ';')
    end
    String(take!(io))
end

function signature_attributes(args)
    attrs = Pair{String, String}["argcount"=>string(length(args))]
    for (i, arg) in enumerate(canonical_arguments(args))
        prefix = "arg$(i)_"
        type_key = signature_type_key(arg)
        append!(
            attrs,
            map(values(SIGNATURE_FIELDS)) do field
                prefix * field.attribute => field_text(field.declared(arg, type_key))
            end
        )
    end
    attrs
end

Base.show(io::IO, arg::ArgumentSpec) = print(
    io,
    arg.kind,
    "(",
    something(arg.symbol, :_),
    ", ",
    isnothing(arg.type) ? "*" : syntax_key(arg.type),
    ", variadic=",
    arg.isvariadic,
    ", default=",
    arg.hasdefault,
    ")"
)
Base.convert(::Type{String}, arg::ArgumentSpec) = sprint(show, arg)



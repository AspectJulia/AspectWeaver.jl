struct PointcutExecutionFunction <: Pointcut
    pattern::OptionalMatcher
    args::Union{Nothing, Vector{ArgumentSpec}}
    file::String
    line::Int
    function PointcutExecutionFunction(
        pattern::OptionalMatcher,
        args = nothing,
        file::String = "",
        line::Int = 0
    )
        new(pattern, isnothing(args) ? nothing : preprocess_argumenttype(args), file, line)
    end
end

@pointcut_macro PointcutExecutionFunction(pattern, args = nothing) =
    PointcutExecutionFunction(pattern, args)

function to_xpath(pc::PointcutExecutionFunction)
    name = isnothing(pc.pattern) ? "@name" : name_predicate(pc.pattern)
    "//function[$name]" * execution_argument_predicates(pc.args)
end

"""Argument conditions shared by named and syntax-specific execution selectors.
Positional conditions apply in order. Keyword conditions that are all named, with
distinct names, apply in name order, as the attributes list keyword declarations;
otherwise `keyword_predicates` counts the declarations each kind of condition may take."""
function execution_argument_predicates(args)
    isnothing(args) && return ""
    path = IOBuffer()
    print(path, "[@argcount='", length(args), "']")
    general = !keywords_by_position(args)
    for (i, arg) in enumerate(args)
        prefix = "@arg$(i)_"
        print_condition_predicate(path, prefix, SIGNATURE_FIELDS.kind, arg)
        general && arg.kind === :kw && continue
        map(field -> print_condition_predicate(path, prefix, field, arg), CONDITION_FIELDS)
    end
    general && keyword_predicates(path, args)
    String(take!(path))
end

"""The test that attribute `field` of the argument at `prefix`, such as `@arg1_`, has
`value`."""
attribute_test(prefix, field::SignatureField, value) =
    string(prefix, field.attribute, "=", xpath_literal(field_text(value)))
print_attribute_test(io, prefix, field::SignatureField, value) =
    print(io, prefix, field.attribute, "=", xpath_literal(field_text(value)))

"""Print the predicate `[test]` of `field` that condition `arg` requires, if any."""
function print_condition_predicate(io, prefix, field::SignatureField, arg)
    required = field.required(arg)
    isnothing(required) && return nothing
    print(io, "[")
    print_attribute_test(io, prefix, field, required)
    print(io, "]")
    nothing
end

"""The test of `field` that condition `arg` requires, or `nothing` when it leaves the
field open."""
function condition_test(prefix, field::SignatureField, arg)
    required = field.required(arg)
    isnothing(required) ? nothing : attribute_test(prefix, field, required)
end

"""Whether condition `arg` leaves the name open."""
unnamed(arg) = isnothing(SIGNATURE_FIELDS.name.required(arg))

"""Push the tests of `fields` that condition `arg` requires, field by field."""
push_condition_tests!(tests, prefix, ::Tuple{}, arg) = tests
function push_condition_tests!(tests, prefix, fields::Tuple, arg)
    test = condition_test(prefix, first(fields), arg)
    isnothing(test) || push!(tests, test)
    push_condition_tests!(tests, prefix, Base.tail(fields), arg)
end

"""Keyword conditions as counts over the keyword places, the XPath form of
`keywords_match`. A named condition takes a declaration of its name and an unnamed one
a declaration whose name no condition gives, with equal variadic and default flags.
Conditions alike in these form a group, whose declarations they take one each exactly
when the group has as many declarations as conditions and, for each type a condition
gives, at least as many declarations of that type as conditions giving it."""
function keyword_predicates(path::IOBuffer, args)
    places = [i for (i, a) in enumerate(args) if a.kind === :kw]
    named = filter(i -> !unnamed(args[i]), places)
    if !isempty(named) &&
       allunique(args[i].symbol for i in named) &&
       !any(i -> args[i].symbol === EMPTY_NAME, named)
        return distinct_keyword_predicates(path, args, places, named)
    end
    # The name literals of each distinct name that a condition gives.
    names = Symbol[]
    literals = Tuple{String, Union{Nothing, String}}[]
    for i in named
        args[i].symbol in names && continue
        push!(names, args[i].symbol)
        push!(literals, name_literals(args[i]))
    end
    for (members, keys) in keyword_groups(args, places)
        total = keyword_count(args, places, first(members), nothing, literals)
        print(path, "[", total, "=", length(members), "]")
        for type in unique(keys)
            typed = keyword_count(args, places, first(members), type, literals)
            print(path, "[", typed, ">=", count(==(type), keys), "]")
        end
    end
    path
end

"""Conditions alike in name and flags, each group as its places in order of appearance
and the types its conditions give. `hasname` follows from the name, so it does not part
the groups."""
function keyword_groups(args, places)
    Key = Tuple{Union{Nothing, Symbol}, Bool, Bool}
    groups = Dict{Key, Vector{Int}}()
    order = Key[]
    for i in places
        key = map(field -> field.required(args[i]), KEYWORD_GROUP_FIELDS)
        haskey(groups, key) || push!(order, key)
        push!(get!(() -> Int[], groups, key), i)
    end
    map(order) do key
        members = groups[key]
        types = String[]
        for i in members
            type = SIGNATURE_FIELDS.type.required(args[i])
            isnothing(type) || push!(types, type)
        end
        (members, types)
    end
end

"""The count, over the keyword places, of the declarations that the group of the
condition at `first_place` may take, with type `type` unless it is `nothing`. A group
without a name excludes the names in `literals`."""
function keyword_count(args, places, first_place::Int, type, literals)
    group = args[first_place]
    own = unnamed(group) ? nothing : name_literals(group)
    terms = map(places) do j
        prefix = "@arg$(j)_"
        tests = String[]
        if isnothing(own)
            isempty(literals) || push!(
                tests,
                "not(" * join((name_test(prefix, n) for n in literals), " or ") * ")"
            )
        else
            push!(tests, name_test(prefix, own))
        end
        push_condition_tests!(tests, prefix, KEYWORD_FLAG_FIELDS, group)
        isnothing(type) ||
            push!(tests, attribute_test(prefix, SIGNATURE_FIELDS.type, type))
        "number(" * join(tests, " and ") * ")"
    end
    "(" * join(terms, " + ") * ")"
end

"""The `_ajkeywords` text of a record's first fields, as a literal: each of `values` after
`|`, then `ending`, which is `|` before an open field and `;` after the type."""
keyword_record_literal(values, ending) = xpath_literal(
    ";" * join("|" * sprint(write_record_text, field_text(v)) for v in values) * ending
)

"""The `keyword_predicates` of `places` when the conditions at `named` give distinct,
nonempty names. Each name is tested on one record of `_ajkeywords` instead of being
counted at every place, which keeps the XPath linear in the conditions. A name declared
exactly once with its condition's flags accounts for one declaration of those flags, so
the declarations no condition names are the declarations with the flags less the named
ones; a group without a name has as many as it has conditions."""
function distinct_keyword_predicates(path::IOBuffer, args, places, named)
    flags(arg) = map(field -> field.required(arg), KEYWORD_FLAG_FIELDS)
    for i in named
        arg = args[i]
        type = SIGNATURE_FIELDS.type.required(arg)
        record =
            isnothing(type) ? keyword_record_literal((arg.symbol, flags(arg)...), "|") :
            keyword_record_literal((arg.symbol, flags(arg)..., type), ";")
        name = keyword_record_literal((arg.symbol,), "|")
        print(path, "[contains(@_ajkeywords,", record, ")]")
        print(path, "[not(contains(substring-after(@_ajkeywords,", name, "),", name, "))]")
    end
    unnamed_places = filter(i -> unnamed(args[i]), places)
    no_names = Tuple{String, Union{Nothing, String}}[]
    for (members, keys) in keyword_groups(args, unnamed_places)
        group_flags = flags(args[first(members)])
        taken = filter(i -> flags(args[i]) == group_flags, named)
        total = keyword_count(args, places, first(members), nothing, no_names)
        print(path, "[", total, "=", length(members) + length(taken), "]")
        for type in unique(keys)
            typed = keyword_count(args, places, first(members), type, no_names)
            print(path, "[", typed)
            if !isempty(taken)
                terms = (
                    "number(contains(@_ajkeywords," *
                    keyword_record_literal((args[i].symbol, group_flags..., type), ";") *
                    "))" for i in taken
                )
                print(path, " - (", join(terms, " + "), ")")
            end
            print(path, ">=", count(==(type), keys), "]")
        end
    end
    path
end

"""The literals of the `name` and `hasname` tests that the named condition `arg`
requires, `hasname`'s `nothing` unless the name is empty. `name_test` writes them at
each place, so they are made once."""
name_literals(arg) = map(KEYWORD_NAME_FIELDS) do field
    required = field.required(arg)
    isnothing(required) ? nothing : xpath_literal(field_text(required))
end

"""The test that the declaration at `prefix` has the name whose `name_literals` are
given: the `name` test, joined with the `hasname` test an explicit empty name needs."""
function name_test(prefix, (name, hasname))
    test = string(prefix, SIGNATURE_FIELDS.name.attribute, "=", name)
    isnothing(hasname) && return test
    string(
        "(",
        test,
        " and ",
        prefix,
        SIGNATURE_FIELDS.hasname.attribute,
        "=",
        hasname,
        ")"
    )
end

"""Internal execution selector for an original anonymous function syntax."""
struct PointcutExecutionSyntax <: Pointcut
    syntax::String
    args::Union{Nothing, Vector{ArgumentSpec}}
    file::String
    line::Int
    function PointcutExecutionSyntax(syntax::String, args, file::String, line::Int)
        new(syntax, isnothing(args) ? nothing : preprocess_argumenttype(args), file, line)
    end
end

to_xpath(pc::PointcutExecutionSyntax) =
    "//function[@syntax=$(xpath_literal(pc.syntax))]" *
    execution_argument_predicates(pc.args)

@pointcut_macro PointcutExecutionDoBlock(args = nothing) =
    PointcutExecutionSyntax("do", args)
@pointcut_macro PointcutExecutionArrow(args = nothing) =
    PointcutExecutionSyntax("arrow", args)
@pointcut_macro PointcutExecutionAnonymousFunction(args = nothing) =
    PointcutExecutionSyntax("anonymous-function", args)

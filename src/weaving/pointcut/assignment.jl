struct PointcutAssignment <: Pointcut
    pattern::OptionalMatcher
    type::Union{Nothing, Symbol, Expr}
    file::String
    line::Int
    function PointcutAssignment(
        pattern::OptionalMatcher,
        file::String = "",
        line::Int = 0;
        type = nothing
    )
        type isa Union{Nothing, Symbol, Expr} || throw(
            ArgumentError(
                "assignment type must be annotation syntax (Symbol, Expr or nothing), not a runtime Type"
            )
        )
        new(pattern, type, file, line)
    end
end

@export_macrowithalias macro PointcutAssignment(pattern, type = nothing)
    # Capture the annotation AST literally: selectors never evaluate type expressions.
    annotation =
        type === :nothing ? nothing :
        type isa QuoteNode ? type.value : Meta.isexpr(type, :quote) ? only(type.args) : type
    :(PointcutAssignment(
        $(esc(pattern)),
        $(string(__source__.file)),
        $(__source__.line);
        type = $(QuoteNode(annotation))
    ))
end

function to_xpath(pc::PointcutAssignment)
    path = "//assign[$(name_predicate(pc.pattern))]"
    isnothing(pc.type) ? path : path * "[@type=$(xpath_literal(syntax_key(pc.type)))]"
end

function validate(_::Type{PointcutAssignment}, advices::Advices)

    if advices.before isa AdviceWithArgs && advices.before.layout == :mutable
        @warn "BeforeWithArgs on PointcutAssignment may allocate reference metadata with the :mutable layout; measure hot paths or consider :typed."
    end

    if advices.after_returning isa AdviceWithArgs &&
       advices.after_returning.layout == :mutable
        @warn "AfterReturningWithArgs on PointcutAssignment may allocate reference metadata with the :mutable layout; measure hot paths or consider :typed."
    end

    true
end

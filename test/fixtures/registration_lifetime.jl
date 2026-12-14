using AspectWeaver, Test

# Run in a subprocess to isolate registration-lifetime GC regressions.
@assert realpath(pathof(AspectWeaver)) == realpath(ARGS[1])
for source in (
    """
    using AspectWeaver
    pc = @PointcutExecutionFunction(:work)
    a = Aspect(pc, @AdviceBefore(jp -> :(() -> println("A"))); name=:A)
    b = Aspect(pc, @AdviceBefore(jp -> :(() -> println("B"))); name=:B)
    setupasp([a, b]; precedence=[:A => :B])
    """,
    """
    using AspectWeaver
    advice = @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> push!(seen, copy(info.args))))
    input = quote
        seen = Any[]
        value = identity(7)
        (value, seen)
    end
    diagnostics = WeaveDiagnostic[]
    output = weave(input, [Aspect(@PointcutCallFunction(:identity), advice)]; diagnostics, call_scope=:complete)
    @assert Core.eval(Module(:ArgumentExample), output) == (7, Any[[7]])
    @assert only(diagnostics).selected_count == 1
    """
)
    scope = Module(gensym(:RegistrationSource))
    Base.include_string(scope, source)
    scope = nothing
    GC.gc()
end
GC.gc()
# Invoke the retained first registration after both defining scopes are gone.
output = Main.asp_code_nr(:(work() = 7))
@test Core.eval(Module(gensym(:RegistrationResult)), output) isa Function
println("REGISTRATION_GC_PASS")

# An Aspect added after setup must bring its own defining module roots.
function temporary_aspect(label)
    scope = Module(gensym(:LateGeneratorSource))
    Core.eval(scope, :(using AspectWeaver))
    Core.eval(
        scope,
        quote
            const label = $(QuoteNode(label))
            struct LateCallable end
            (generator::LateCallable)(jp) = :(() -> push!(events, $(QuoteNode(label))))
            generator = LateCallable()
            Aspect(@PointcutExecutionFunction(:work), @AdviceBefore(generator))
        end
    )
end
live = Aspect[]
setupasp(live)
push!(live, temporary_aspect(:first))
GC.gc()
input = :(
    begin
        events=Symbol[]
        work() = 7
        work()
        events
    end
)
@test Core.eval(Module(gensym(:LateResult)), Main.asp_code_nr(input)) == [:first]
live[1] = temporary_aspect(:replacement)
GC.gc()
@test Core.eval(Module(gensym(:LateResult)), Main.asp_code_nr(input)) == [:replacement]
empty!(live)
GC.gc()
@test Core.eval(Module(gensym(:LateResult)), Main.asp_code_nr(input)) == Symbol[]
println("LIVE_ARRAY_GC_PASS")

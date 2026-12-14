@testset "Structured selection diagnostics" begin
    ex = Meta.parseall(
        "events=Symbol[]\nidentity(identity(1))\nidentity(1)\n";
        filename = "diagnostic-source.jl"
    )
    before = @AdviceBefore(jp -> :(() -> push!(events, :advice)))
    paths = [
        "(//call[@name='identity'])[1]",
        "(//call[@name='identity'])[last()]",
        "//call[@name='identity']",
        "//call[@name='missing']"
    ]
    aspects = [Aspect(@PointcutXPath(path), before) for path in paths]
    diagnostics = WeaveDiagnostic[]
    output = weave(ex, aspects; diagnostics)
    reports = filter(d -> d.kind in (:matched, :no_match), diagnostics)
    @test getproperty.(reports, :selected_count) == [1, 1, 3, 0]
    @test getproperty.(reports, :applied_count) == [1, 1, 3, 0]
    @test getproperty.(reports, :aspect_index) == [1, 2, 3, 4]
    @test all(d -> d.advices == [:before], reports)
    @test reports[4].kind == :no_match
    @test getproperty.(reports[3].locations, :file) == fill("diagnostic-source.jl", 3)
    @test getproperty.(reports[3].locations, :line) == [2, 2, 3]
    index = AspectWeaver.Weaving.structure_index(ex)
    @test getproperty.(reports[3].locations, :position) ==
          first.(AspectWeaver.Weaving.selected_occurrences(index, paths[3]))
    outcomes = map((output, weave(ex, aspects))) do ast
        scope = Module(gensym(:DiagnosticExecution))
        value = Core.eval(scope, ast)
        (value, Core.eval(scope, :events))
    end
    @test outcomes[1] == outcomes[2] == (1, fill(:advice, 5))
    unknown = WeaveDiagnostic[]
    weave(:(identity(1)), [aspects[3]]; diagnostics = unknown)
    @test only(only(unknown).locations).file === nothing
    @test only(only(unknown).locations).line === nothing

    tagged = :(@attr hot identity(1))
    records = WeaveDiagnostic[]
    noop = @AdviceBefore(jp -> :(() -> nothing))
    woven = weave(
        tagged,
        [Aspect(@PointcutXPath("//call[@attr='hot']"), noop)];
        diagnostics = records
    )
    @test only(records).selected_count == 1
    @test only(only(records).locations).attributes == [:hot]
    @test Core.eval(Module(gensym(:TaggedDiagnostic)), woven) == 1
end

@testset "Parsed keyword anonymous functions retain defaults and execution" begin
    # Julia 1.10 uses a tuple for function syntax and a block for arrow syntax.
    # Both remain supported; a block is not solely a legacy parser layout.
    for source in ("function (a; k=2) a+k end", "(a; k=2) -> a+k")
        definition = Meta.parse(source)
        fixture = (
            init = :(events=Any[]),
            body = Expr(:block, Expr(:(=), :g, definition), :((g(1), g(1; k = 5)))),
            observe = :(copy(events))
        )
        native = run_fixture(fixture)
        @test native.exception === nothing
        @test native.value == (3, 6)
        pc = definition.head == :function ? (@PCExecAnonFunc()) : (@PCExecArrow())
        selected = AspectWeaver.Weaving.selected_occurrences(
            AspectWeaver.Weaving.structure_index(fixture.body),
            pc
        )
        @test length(selected) == 1
        metadata = AspectWeaver.to_xml(only(selected)[2])
        @test metadata["argcount"] == "2"
        @test metadata["arg2_name"] == "k"
        @test metadata["arg2_kind"] == "kw"
        @test metadata["arg2_default"] == "true"
        for strict in (true, false)
            records = WeaveDiagnostic[]
            trace = @AdviceBefore(jp -> :(() -> push!(events, :advice)))
            result = run_fixture(
                fixture;
                transform = ex ->
                    weave(ex, [Aspect(pc, trace)]; strict, diagnostics = records)
            )
            @test result.exception === nothing
            @test result.value == native.value
            @test result.observation == [:advice, :advice]
            @test result.input_unchanged
            @test only(records).kind == :matched
            @test only(records).applied_count == 1
        end
    end
end

@testset "Diagnostic failure categories and strict mode" begin
    input = Meta.parseall(
        "events=Symbol[]\nidentity.([1,2])\nidentity(3)\n";
        filename = "unsupported.jl"
    )
    aspect = Aspect(
        @PointcutCallFunction(:identity),
        @AdviceBeforeWithArgs(jp -> :((refs, args) -> push!(events, :advice)))
    )
    records = WeaveDiagnostic[]
    err = try
        weave(input, [aspect]; diagnostics = records, call_scope = :complete)
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("unsupported.jl:2", sprint(showerror, err))
    @test only(records).kind == :unsupported
    @test only(only(records).locations).line == 2
    empty!(records)
    woven = weave(
        input,
        [aspect];
        strict = false,
        diagnostics = records,
        call_scope = :complete
    )
    @test getproperty.(records, :kind) == [:unsupported, :matched]
    @test records[2].selected_count == 2
    @test records[2].applied_count == 1
    scope = Module(gensym(:Tolerant))
    @test Core.eval(scope, woven) == 3
    @test Core.eval(scope, :events) == [:advice]
    @test AspConfig().strict
    logger = Test.TestLogger()
    with_logger(logger) do
        weave(input, [aspect]; config = AspConfig(strict = false), call_scope = :complete)
    end
    @test any(
        log -> log.level == Logging.Warn && occursin("unsupported.jl:2", log.message),
        logger.logs
    )

    for bad in (42, :symbol)
        records = WeaveDiagnostic[]
        @test_throws ArgumentError weave(bad; diagnostics = records)
        @test only(records).kind == :invalid_input
    end
    records = WeaveDiagnostic[]
    invalid = Aspect(@PointcutXPath("//*["), @AdviceBefore(jp -> :(() -> nothing)))
    @test_throws AspectWeaver.Weaving.EzXML.XMLError weave(
        :(identity(1)),
        [invalid];
        diagnostics = records
    )
    @test only(records).kind == :invalid_input
    records = WeaveDiagnostic[]
    invalid = Aspect(@PointcutXPath("//module"), @AdviceAfter(jp -> :(() -> nothing)))
    @test_throws ArgumentError weave(:(module M end), [invalid]; diagnostics = records)
    @test only(records).kind == :invalid_input
    records = WeaveDiagnostic[]
    original = ErrorException("generator failure")
    broken = Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> throw(original)))
    caught = try
        weave(:(identity(1)), [broken]; strict = false, diagnostics = records)
        nothing
    catch e
        e
    end
    @test caught === original
    @test last(records).kind == :internal_error
    @test last(records).exception === original
    records = WeaveDiagnostic[]
    wrong = Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> 1))
    @test_throws ArgumentError weave(:(identity(1)), [wrong]; diagnostics = records)
    @test last(records).kind == :invalid_input
    records = WeaveDiagnostic[]
    unknown_syntax = Expr(
        :toplevel,
        LineNumberNode(12, :unknown_source),
        Expr(:function, :unsupported, Expr(:block))
    )
    @test_throws ArgumentError weave(unknown_syntax, [aspect]; diagnostics = records)
    @test only(records).kind == :unsupported
    @test only(only(records).locations).line == 12
    empty!(records)
    @test weave(unknown_syntax, [aspect]; strict = false, diagnostics = records) isa Expr
    @test first(records).kind == :unsupported
end

@testset "Function declarations without methods and anonymous function blocks" begin
    # Valid declarations are accepted in strict mode.
    init = :(events = Any[])
    trace = @AdviceBefore(jp -> :(() -> push!(events, :advice)))
    zero = (init, body = quote
        function foo end
        foo(x) = x
        foo(1)
    end, observe = :(copy(events)))
    result = run_fixture(
        zero;
        transform = ex ->
            public_weave(ex, [Aspect(@PointcutCallFunction(:foo), trace)])
    )
    @test result.exception === nothing
    @test result.value == 1
    @test result.observation == [:advice]
    @test isempty(AspectWeaver.Weaving.listepath(quote
        function foo end
    end))
    index = AspectWeaver.Weaving.structure_index(zero.body)
    @test length(
        AspectWeaver.Weaving.selected_occurrences(index, "//function[@name='foo']")
    ) == 1

    anonymous = (init, body = quote
        g = function (a, b = 1)
            push!(events, :body)
            a + b
        end
        (g(2), g(2, 5))
    end, observe = :(copy(events)))
    @test run_fixture(anonymous).exception === nothing
    result = run_fixture(
        anonymous;
        transform = ex -> public_weave(ex, [Aspect(@PointcutCallFunction(:+), trace)])
    )
    @test result.exception === nothing
    @test result.value == (3, 7)
    @test result.observation == [:body, :advice, :body, :advice]
    paths = AspectWeaver.Weaving.listepath(anonymous.body)
    @test any(
        p ->
            occursin("function[@argcount='2']", p) &&
            occursin("[@arg2_name='b']", p) &&
            occursin("[@arg2_default='true']", p),
        paths
    )
    result = run_fixture(
        anonymous;
        transform = ex ->
            public_weave(ex, [Aspect(@PointcutXPath("//function[not(@name)]"), trace)])
    )
    @test result.exception === nothing
    @test result.value == (3, 7)
    @test result.observation == [:advice, :body, :advice, :body]

    # Signatures that are neither declarations nor call/tuple forms still fail.
    @test_throws ArgumentError AspectWeaver.Weaving.structure_index(
        Expr(:function, :unsupported, Expr(:block))
    )
    @test_throws ArgumentError AspectWeaver.Weaving.listepath(
        Expr(:function, Expr(:ref, :a, 1), Expr(:block))
    )
    records = WeaveDiagnostic[]
    malformed =
        Expr(:block, Expr(:function, Expr(:ref, :a, 1), Expr(:block)), :(identity(1)))
    weave(
        malformed,
        [Aspect(@PointcutCallFunction(:identity), trace)];
        strict = false,
        diagnostics = records
    )
    @test getproperty.(records, :kind) == [:unsupported, :matched]
end

@testset "Anonymous function blocks with keyword signatures" begin
    # Construct an anonymous function with a block signature.
    init = :(events = Any[])
    body = Expr(:call, :+, :a, :k)
    blockform = Expr(:function, Expr(:block, :a, Expr(:(=), :k, 2)), Expr(:block, body))
    fixture = (
        init,
        body = Expr(:block, Expr(:(=), :g, blockform), :((g(1), g(1; k = 5)))),
        observe = :(copy(events))
    )
    paths = AspectWeaver.Weaving.listepath(fixture.body)
    @test any(
        p ->
            occursin("function[@argcount='2']", p) &&
            occursin("[@arg2_kind='kw'][@arg2_name='k']", p) &&
            occursin("[@arg2_default='true']", p),
        paths
    )
    trace = @AdviceBefore(jp -> :(() -> push!(events, :advice)))
    result = run_fixture(
        fixture;
        transform = ex -> public_weave(ex, [Aspect(@PointcutCallFunction(:+), trace)])
    )
    @test result.exception === nothing
    @test result.value == (3, 6)
    @test result.observation == [:advice, :advice]
end

@testset "Diagnostic attributes are deduplicated without sharing mutable copies" begin
    index = (locations = Dict((1,) => ("owned.jl", 7)),)
    attributes = Symbol[:first, :first, :second]
    location = AspectWeaver.Weaving.diagnostic_location(index, (1,), (; attributes))
    @test location.attributes == [:first, :second]
    @test location.file == "owned.jl" && location.line == 7
    push!(location.attributes, :added)
    @test attributes == [:first, :first, :second]
    empty_attributes = Symbol[]
    first = AspectWeaver.Weaving.diagnostic_location(
        index,
        (1,),
        (attributes = empty_attributes,)
    )
    second = AspectWeaver.Weaving.diagnostic_location(
        index,
        (1,),
        (attributes = empty_attributes,)
    )
    @test first.attributes !== second.attributes
    @test first.attributes !== empty_attributes
    push!(first.attributes, :added)
    @test isempty(second.attributes) && isempty(empty_attributes)
end

@testset "Expected static match counts per named Aspect" begin
    source = "events=Symbol[]\nsave(x) = x\nsave(1)\nsave(2)\nidentity(3)\n"
    ex = Meta.parseall(source; filename = "expect-source.jl")
    runs = Ref(0)
    counted = @AdviceBefore(jp -> (runs[] += 1; :(() -> push!(events, :advice))))
    aspects = [
        Aspect(@PointcutCallFunction(:save), counted; name = :audit_save),
        Aspect(@PointcutCallFunction(:missing), counted; name = :absent),
        Aspect(@PointcutCallFunction(:identity), counted)
    ]

    # A satisfied contract leaves the generated code and the diagnostics unchanged.
    plain_records = WeaveDiagnostic[]
    plain = weave(ex, aspects; sym_prefix = :expect, diagnostics = plain_records)
    for expect in (
        Dict(:audit_save => 2, :absent => 0),
        Dict(:audit_save => 1:2),
        [:audit_save => 2:2, :absent => 0:0],
        (:absent => 0,),
        Dict{Symbol, Int}(),
        nothing
    )
        records = WeaveDiagnostic[]
        woven = weave(
            ex,
            aspects;
            sym_prefix = :expect,
            diagnostics = records,
            expect_matches = expect
        )
        @test woven == plain
        @test getproperty.(records, :kind) == getproperty.(plain_records, :kind)
        @test getproperty.(records, :selected_count) ==
              getproperty.(plain_records, :selected_count)
    end
    @test Core.eval(Module(gensym(:ExpectWeave)), plain) == 3

    # Outside the range: the weave throws before any Advice generator runs, also
    # without strict, and records the violation.
    for strict in (true, false)
        runs[] = 0
        records = WeaveDiagnostic[]
        err = try
            weave(
                ex,
                aspects;
                strict,
                diagnostics = records,
                expect_matches = Dict(:audit_save => 1:1)
            )
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test occursin("audit_save", err.msg)
        @test occursin("1:1", err.msg)
        @test occursin("selected 2", err.msg)
        @test runs[] == 0
        violation = last(records)
        @test violation.kind === :invalid_input
        @test violation.aspect_index == 1
        @test violation.exception === err
        @test count(r -> r.kind === :internal_error, records) == 0
    end
    runs[] = 0
    err = try
        weave(ex, aspects; expect_matches = Dict(:absent => 1, :audit_save => 5))
        nothing
    catch caught
        caught
    end
    @test err isa ArgumentError
    @test occursin("absent", err.msg) && occursin("selected 0", err.msg)
    @test occursin("audit_save", err.msg) && occursin("expected 5", err.msg)
    @test runs[] == 0

    # Invalid contracts are input errors, reported before preprocessing.
    for expect in (
        Dict(:unknown => 1),
        [:audit_save => 1, :audit_save => 2],
        Dict(:audit_save => -1),
        Dict(:audit_save => 2:1),
        Dict(:audit_save => -1:2),
        Dict(:audit_save => "2"),
        Dict("audit_save" => 2),
        [:audit_save],
        :audit_save => 2
    )
        records = WeaveDiagnostic[]
        @test_throws ArgumentError weave(
            ex,
            aspects;
            diagnostics = records,
            expect_matches = expect
        )
        @test only(records).kind === :invalid_input
        @test runs[] == 0
    end
    @test_throws "unknown" weave(ex, aspects; expect_matches = Dict(:unknown => 1))
    @test_throws "twice" weave(
        ex,
        aspects;
        expect_matches = [:audit_save => 1, :audit_save => 2]
    )
    @test_throws ArgumentError weave(ex, Aspect[]; expect_matches = Dict(:absent => 0))

    # Only static occurrences count: dynamic guards and control-flow entries do not.
    flow_code = quote
        target(x) = x
        entry(x) = target(x)
        (entry(1), target(2))
    end
    mark = @AdviceBefore(jp -> :(() -> nothing))
    flow = Aspect(
        @PointcutCallFunction(:target) & CFlow(@PointcutExecutionFunction(:entry)),
        mark;
        name = :flow
    )
    records = WeaveDiagnostic[]
    weave(
        flow_code,
        [flow];
        diagnostics = records,
        call_scope = :complete,
        expect_matches = Dict(:flow => 2)
    )
    @test only(filter(r -> r.kind === :matched, records)).selected_count == 2
    @test_throws "selected 2" weave(
        flow_code,
        [flow];
        call_scope = :complete,
        expect_matches = Dict(:flow => 1)
    )

    # preview_weave takes the same contract and reports a violation as a failure.
    preview = preview_weave(
        ex,
        aspects;
        sym_prefix = :expect,
        expect_matches = Dict(:audit_save => 2)
    )
    @test preview.after == preview_weave(ex, aspects; sym_prefix = :expect).after
    @test preview.after == plain
    for detail in (:full, :generated, :summary)
        runs[] = 0
        @test_throws "audit_save" preview_weave(
            ex,
            aspects;
            detail,
            expect_matches = Dict(:audit_save => 0)
        )
        failure =
            try_preview_weave(ex, aspects; detail, expect_matches = Dict(:audit_save => 0))
        @test failure isa PreviewFailure
        @test failure.stage === :selection
        @test failure.exception isa ArgumentError
        @test runs[] == 0
    end
end

struct DiagnosticDisplayFails <: Exception end
const DIAGNOSTIC_DISPLAY_CALLS = Ref(0)
function Base.showerror(::IO, ::DiagnosticDisplayFails)
    DIAGNOSTIC_DISPLAY_CALLS[] += 1
    error("showerror failed")
end
struct DiagnosticDisplayInterrupted <: Exception end
Base.showerror(::IO, ::DiagnosticDisplayInterrupted) = throw(InterruptException())

@testset "A failing showerror keeps the original exception" begin
    W = AspectWeaver.Weaving
    T = AspectWeaver.Tools
    original = DiagnosticDisplayFails()
    fallback = W.diagnostic_message(original)
    @test occursin("DiagnosticDisplayFails", fallback)
    @test W.diagnostic_message(ErrorException("plain")) ==
          sprint(showerror, ErrorException("plain"))
    @test_throws InterruptException W.diagnostic_message(DiagnosticDisplayInterrupted())

    aspect = Aspect(@PointcutCallFunction(:identity), @AdviceBefore(_ -> throw(original)))
    for diagnostics in (true, false), strict in (true, false)
        records = WeaveDiagnostic[]
        DIAGNOSTIC_DISPLAY_CALLS[] = 0
        caught = try
            with_logger(Test.TestLogger()) do
                diagnostics ?
                weave(:(identity(1)), [aspect]; diagnostics = records, strict) :
                weave(:(identity(1)), [aspect]; strict)
            end
            nothing
        catch err
            err
        end
        @test caught === original
        @test DIAGNOSTIC_DISPLAY_CALLS[] == 1
        if diagnostics
            # The same records as for a generator whose exception can be shown.
            @test getproperty.(records, :kind) == [:matched, :internal_error]
            record = last(records)
            @test record.kind == :internal_error
            @test record.exception === original
            @test record.message == fallback
        end
    end

    context = W.DiagnosticContext(WeaveDiagnostic[], false, false, nothing)
    location = JoinPointLocation((1,), "source.jl", 3, Symbol[])
    @test isnothing(W.unsupported!(context, original, location))
    @test only(context.records).kind == :unsupported
    @test occursin(fallback, only(context.records).message)

    failure = T.inspection_failure(:indexing, original, WeaveDiagnostic[])
    @test failure.failure.exception_type === DiagnosticDisplayFails
    @test failure.failure.message == fallback
    parsed = T.parsing_failure(original, LineNumberNode(1, :x), "x.jl")
    @test parsed.failure.message == fallback

    preview = with_logger(Test.TestLogger()) do
        try_preview_weave(:(identity(1)), [aspect])
    end
    @test preview isa PreviewFailure
    @test preview.exception === original
    @test occursin(fallback, sprint(show, MIME"text/plain"(), preview))

    @test T.compare_exception((; exception = original, threw = true), true) ==
          (DiagnosticDisplayFails, fallback)

    # The record tells the fallback text from a shown message.
    records = WeaveDiagnostic[]
    with_logger(Test.TestLogger()) do
        try
            weave(:(identity(1)), [aspect]; diagnostics = records)
        catch
        end
    end
    @test last(records).message_fallback
    @test last(records).backtrace isa Vector
    @test !first(records).message_fallback
    @test only(context.records).message_fallback
    shown = W.DiagnosticContext(WeaveDiagnostic[], false, false, nothing)
    W.unsupported!(shown, ErrorException("plain"), location)
    @test !only(shown.records).message_fallback
end

@noinline diagnostic_backtrace_thrower(err) = throw(err)

@testset "A failing generator keeps its backtrace" begin
    sentinel = ErrorException("backtrace sentinel")
    runs = Ref(0)
    failing = Aspect(
        @PointcutCallFunction(:identity),
        @AdviceBefore(jp -> (runs[] += 1; diagnostic_backtrace_thrower(sentinel)))
    )
    for strict in (true, false)
        records = WeaveDiagnostic[]
        runs[] = 0
        caught = with_logger(Test.TestLogger()) do
            try
                weave(:(identity(1)), [failing]; diagnostics = records, strict)
                nothing
            catch err
                err
            end
        end
        @test caught === sentinel
        # The generator runs once; the backtrace is not obtained by running it again.
        @test runs[] == 1
        @test getproperty.(records, :kind) == [:matched, :internal_error]
        matched, record = records
        @test isnothing(matched.backtrace)
        @test record.exception === sentinel
        @test record.aspect_index == 1
        @test record.advices == [:before]
        @test !record.message_fallback
        @test record.backtrace isa Vector
        frames = stacktrace(record.backtrace)
        @test any(f -> f.func === :diagnostic_backtrace_thrower, frames)
    end

    # Other failures keep no backtrace.
    records = WeaveDiagnostic[]
    invalid = Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> 1))
    @test_throws ArgumentError weave(:(identity(1)), [invalid]; diagnostics = records)
    @test last(records).kind == :invalid_input
    @test isnothing(last(records).backtrace)

    # The positional constructor of eight fields is kept.
    plain = WeaveDiagnostic(:matched, 1, 0, 0, Symbol[], JoinPointLocation[], "", nothing)
    @test isnothing(plain.backtrace)
    @test !plain.message_fallback

    # Version 2 reports keep their diagnostic fields; backtraces are not reported.
    records = WeaveDiagnostic[]
    with_logger(Test.TestLogger()) do
        try
            weave(:(identity(1)), [failing]; diagnostics = records)
        catch
        end
    end
    data = report_data(records)
    @test data.schema_version == 2
    @test keys(last(data.diagnostics)) == (
        :code,
        :aspect_index,
        :aspect_name,
        :selected_count,
        :applied_count,
        :advices,
        :locations,
        :message,
        :exception_type
    )
    @test !occursin("\"backtrace\":", report_json(records))
    @test !occursin("\"message_fallback\":", report_json(records))
end

module ExpectBundleProvider
using AspectWeaver
const runs = Ref(0)
const counted = @AdviceBefore(jp -> (runs[] += 1; :(() -> nothing)))
bundle() = AspectBundle(
    @__MODULE__;
    aspects = (
        audit_save = Aspect(@PointcutCallFunction(:save), counted),
        absent = Aspect(@PointcutCallFunction(:missing), counted)
    )
)
end

@testset "Expected static match counts through snapshots and bundles" begin
    source = "save(x) = x
save(1)
save(2)
identity(3)
"
    ex = Meta.parseall(source; filename = "expect-snapshot.jl")
    runs = Ref(0)
    counted = @AdviceBefore(jp -> (runs[] += 1; :(() -> nothing)))
    aspects = [
        Aspect(@PointcutCallFunction(:save), counted; name = :audit_save),
        Aspect(@PointcutCallFunction(:missing), counted; name = :absent),
        Aspect(@PointcutCallFunction(:identity), counted)
    ]
    snapshot = inspect_aspects(aspects; sym_prefix = :expect)

    # Satisfied or absent contracts leave the snapshot weave unchanged.
    plain_records = WeaveDiagnostic[]
    plain = weave(ex, snapshot; diagnostics = plain_records)
    @test plain == weave(ex, aspects; sym_prefix = :expect)
    for expect in (Dict(:audit_save => 2, :absent => 0), [:audit_save => 1:2], nothing)
        records = WeaveDiagnostic[]
        @test weave(ex, snapshot; diagnostics = records, expect_matches = expect) == plain
        @test getproperty.(records, :kind) == getproperty.(plain_records, :kind)
        @test preview_weave(ex, snapshot; expect_matches = expect).after == plain
    end

    # A violation throws before any Advice generator runs, also without strict.
    for strict in (true, false)
        runs[] = 0
        records = WeaveDiagnostic[]
        err = try
            weave(
                ex,
                snapshot;
                strict,
                diagnostics = records,
                expect_matches = Dict(:audit_save => 1)
            )
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test occursin("audit_save", err.msg) && occursin("selected 2", err.msg)
        @test runs[] == 0
        @test last(records).kind === :invalid_input
        @test last(records).aspect_index == 1
    end
    for expect in (Dict(:unknown => 1), [:audit_save => 1, :audit_save => 2])
        records = WeaveDiagnostic[]
        @test_throws ArgumentError weave(
            ex,
            snapshot;
            diagnostics = records,
            expect_matches = expect
        )
        @test only(records).kind === :invalid_input
    end
    for detail in (:full, :generated, :summary)
        runs[] = 0
        @test_throws "selected 2" preview_weave(
            ex,
            snapshot;
            detail,
            expect_matches = Dict(:audit_save => 0)
        )
        failure =
            try_preview_weave(ex, snapshot; detail, expect_matches = Dict(:audit_save => 0))
        @test failure isa PreviewFailure
        @test failure.stage === :selection
        @test runs[] == 0
    end

    # Bundles name their Aspects by the qualified names of the snapshot they build.
    provider = ExpectBundleProvider
    bundle = provider.bundle()
    names = [aspect.name for aspect in inspect_aspects(bundle).aspects]
    save_name = only(filter(name -> endswith(string(name), ".audit_save"), names))
    absent_name = only(filter(name -> endswith(string(name), ".absent"), names))
    bundle_plain = weave(ex, bundle; sym_prefix = :expect)
    @test weave(
        ex,
        bundle;
        sym_prefix = :expect,
        expect_matches = Dict(save_name => 2, absent_name => 0)
    ) == bundle_plain
    @test preview_weave(
        ex,
        bundle;
        sym_prefix = :expect,
        expect_matches = Dict(save_name => 2)
    ).after == bundle_plain
    provider.runs[] = 0
    @test_throws "selected 2" weave(ex, bundle; expect_matches = Dict(save_name => 3))
    @test_throws "unknown" weave(ex, bundle; expect_matches = Dict(:audit_save => 2))
    # A short name that ends a qualified Aspect name points to the qualified one.
    short = try
        weave(ex, bundle; expect_matches = Dict(:audit_save => 2))
    catch err
        err
    end
    @test short isa ArgumentError
    @test occursin("unknown Aspect name :audit_save", short.msg)
    @test occursin("qualified names, use $(repr(save_name))", short.msg)
    @test !occursin(repr(absent_name), short.msg)
    # Without such a qualified name, the message names only the unknown one.
    other = try
        weave(ex, bundle; expect_matches = Dict(:unrelated => 2))
    catch err
        err
    end
    @test other.msg == "expect_matches names unknown Aspect name :unrelated"
    for detail in (:full, :generated, :summary)
        @test_throws "selected 0" preview_weave(
            ex,
            bundle;
            detail,
            expect_matches = Dict(absent_name => 1)
        )
    end
    @test provider.runs[] == 0

    # Prepared inspection contexts still take no contract.
    context = prepare_inspection_context(ex)
    @test_throws MethodError preview_weave(
        context,
        snapshot;
        expect_matches = Dict(:audit_save => 2)
    )
    @test_throws MethodError preview_weave(
        context,
        bundle;
        expect_matches = Dict(save_name => 2)
    )
end

# Expr occurrences, as `max_output_nodes` counts them: through Expr arguments and QuoteNode
# values, one per position even when an object is shared, without `:line` metadata.
budget_count(x) =
    x isa QuoteNode ? budget_count(x.value) :
    x isa Expr ? (x.head === :line ? 0 : 1 + sum(budget_count, x.args; init = 0)) : 0

isdefined(@__MODULE__, :GeneratedNames) ||
    include(joinpath(@__DIR__, "support", "generated_names.jl"))

"""Whether `a` and `b` are the same code up to the numbers of generated names."""
budget_same(a, b) = ==(
    (repr(GeneratedNames.rename_generated(x, GeneratedNames.Renamer())) for x in (a, b))...
)

@testset "Output limit after two non-strict rejections" begin
    source =
        Meta.parseall("target(x) = x\n@attr tracked target(1)\n@attr tracked target(2)")
    advice = @AdviceBeforeWithArgs(:typed, _ -> :((refs, info) -> @noinline(nothing)))
    aspects = [Aspect(PC(:call_function; pattern = :target), advice)]
    prior = WeaveDiagnostic[]
    weave(source, aspects; strict = false, diagnostics = prior)
    @test getproperty.(prior, :kind) == [:matched, :unsupported, :unsupported]
    for prefix in (WeaveDiagnostic[], prior)
        records = copy(prefix)
        err = try
            weave(source, aspects; strict = false, diagnostics = records, max_output_nodes = 1)
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test all(i -> records[i] === prefix[i], eachindex(prefix))
        added = records[(length(prefix)+1):end]
        @test getproperty.(added, :kind) ==
              [:matched, :unsupported, :unsupported, :output_limit]
        @test last(added).exception === err
    end
end

@testset "An earlier weave recorded the same exception" begin
    err = ErrorException("observer failure")
    observer = (; before = _ -> throw(err))
    records = WeaveDiagnostic[]
    for call = 1:2
        prefix = copy(records)
        caught = try
            weave(:(identity(1)), Aspect[]; diagnostics = records, _inspection = observer)
            nothing
        catch failure
            failure
        end
        @test caught === err
        @test length(records) == call
        @test all(i -> records[i] === prefix[i], eachindex(prefix))
        @test last(records).kind === :internal_error
        @test last(records).exception === caught
    end
end

@testset "Output node budget" begin
    ex = Meta.parseall(
        "flag(_) = true\nwork(x) = x\nwork(1)\n";
        filename = "budget-source.jl"
    )
    runs = Ref(0)
    order = Int[]
    pc = @PointcutCallFunction(:work)
    # Conditional Rewrite layers at one position: each copies the code inside it.
    layer(i) = Aspect(
        pc & RuntimeIf(:flag),
        @AdviceRewrite((jp, e) -> (runs[] += 1; push!(order, i); :($e + $i)));
        name = Symbol(:layer, i)
    )
    layers(k) = [layer(i) for i = 1:k]

    # Without the option or within the limit, the output and the diagnostics are the
    # same, and each generator runs once.
    sizes = Int[]
    for k = 1:4
        runs[] = 0
        plain_records = WeaveDiagnostic[]
        plain = weave(ex, layers(k); sym_prefix = :budget, diagnostics = plain_records)
        @test runs[] == k
        push!(sizes, budget_count(plain))
        @test Core.eval(Module(gensym(:Budget)), plain) == 1 + sum(1:k)
        for limit in (nothing, sizes[k], 10 * sizes[k], typemax(Int))
            runs[] = 0
            records = WeaveDiagnostic[]
            woven = weave(
                ex,
                layers(k);
                sym_prefix = :budget,
                diagnostics = records,
                max_output_nodes = limit
            )
            @test budget_same(woven, plain)
            @test runs[] == k
            @test getproperty.(records, :kind) == getproperty.(plain_records, :kind)
        end
    end
    # Each conditional layer about doubles the code.
    @test all(sizes[k+1] > 3 * sizes[k] ÷ 2 for k = 1:3)

    # Over the limit at a layer: the weave stops before the next layer, so the outer
    # Rewrite generators never run, also without strict.
    for strict in (true, false)
        runs[] = 0
        empty!(order)
        records = WeaveDiagnostic[]
        err = try
            weave(ex, layers(4); strict, diagnostics = records, max_output_nodes = 5)
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test occursin("max_output_nodes = 5 exceeded", err.msg)
        @test occursin("layer 4 of 4", err.msg)
        @test occursin("AST position (6,)", err.msg)
        @test occursin("budget-source.jl:3", err.msg)
        @test occursin(":layer4", err.msg)
        @test runs[] == 1
        @test order == [4]
        limit = last(records)
        @test limit.kind === :output_limit
        @test limit.exception === err
        @test limit.aspect_index == 4
        @test limit.advices == [:around]
        @test only(limit.locations).position == (6,)
        @test only(limit.locations).line == 3
        @test count(r -> r.kind === :internal_error, records) == 0
        @test count(r -> r.kind === :output_limit, records) == 1
    end
    # A later layer over the limit: the inner generators ran once each.
    runs[] = 0
    empty!(order)
    err = try
        weave(ex, layers(4); max_output_nodes = sizes[2])
        nothing
    catch caught
        caught
    end
    @test err isa ArgumentError
    @test occursin("max_output_nodes = $(sizes[2]) exceeded", err.msg)
    @test occursin("layer 2 of 4", err.msg)
    @test runs[] == 3
    @test order == [4, 3, 2]

    # The output alone over the limit: positions within it are woven, and the record
    # names no position.
    many = Meta.parseall("work(x) = x\n" * join(("work($i)" for i = 1:20), "\n"))
    rewrite_once = [Aspect(pc, @AdviceRewrite((jp, e) -> (runs[] += 1; :($e + 1))))]
    one = budget_count(weave(Meta.parseall("work(x) = x\nwork(1)"), rewrite_once))
    runs[] = 0
    records = WeaveDiagnostic[]
    err = try
        weave(many, rewrite_once; diagnostics = records, max_output_nodes = one)
        nothing
    catch caught
        caught
    end
    @test err isa ArgumentError
    @test occursin("woven output", err.msg)
    @test occursin("max_output_nodes = $one", err.msg)
    @test runs[] == 20
    @test last(records).kind === :output_limit
    @test last(records).exception === err
    @test isnothing(last(records).aspect_index)
    @test isempty(last(records).locations)

    # A generator may make the code smaller: the input size is not checked.
    deep = Meta.parseall("work(x) = x\nwork(" * "g("^60 * "1" * ")"^60 * ")\n")
    small = [Aspect(pc, @AdviceRewrite((jp, e) -> (runs[] += 1; :(identity(0)))))]
    plain = weave(deep, small; sym_prefix = :budget)
    @test budget_count(plain) < budget_count(deep)
    runs[] = 0
    @test budget_same(
        weave(deep, small; sym_prefix = :budget, max_output_nodes = budget_count(plain)),
        plain
    )
    @test runs[] == 1
    @test_throws "max_output_nodes" weave(
        deep,
        small;
        max_output_nodes = budget_count(plain) - 1
    )

    # Invalid limits are input errors, reported before any generator runs.
    for limit in (0, -1, true, 1.5, "10", :x, [10], big"0")
        runs[] = 0
        records = WeaveDiagnostic[]
        @test_throws ArgumentError weave(
            ex,
            layers(1);
            diagnostics = records,
            max_output_nodes = limit
        )
        @test only(records).kind === :invalid_input
        @test occursin("max_output_nodes", only(records).message)
        @test runs[] == 0
    end
    for limit in (Int8(100), big"100", UInt(100))
        @test budget_same(
            weave(ex, layers(1); sym_prefix = :budget, max_output_nodes = limit),
            weave(ex, layers(1); sym_prefix = :budget)
        )
    end

    # Previews take the option for every detail and stop at the weave stage.
    for detail in (:full, :generated, :summary)
        preview = preview_weave(ex, layers(2); sym_prefix = :budget, detail)
        bounded = preview_weave(
            ex,
            layers(2);
            sym_prefix = :budget,
            detail,
            max_output_nodes = sizes[2]
        )
        @test detail === :summary || budget_same(bounded.after, preview.after)
        @test getproperty.(bounded.diagnostics, :kind) ==
              getproperty.(preview.diagnostics, :kind)
        runs[] = 0
        @test_throws "max_output_nodes" preview_weave(
            ex,
            layers(4);
            detail,
            max_output_nodes = 5
        )
        @test runs[] == 1
        failure = try_preview_weave(ex, layers(4); detail, max_output_nodes = 5)
        @test failure isa PreviewFailure
        @test failure.stage === :weave
        @test last(failure.diagnostics).kind === :output_limit
    end

    # Snapshots and bundles pass the option as the Aspect list does.
    snapshot = inspect_aspects(layers(3); sym_prefix = :budget)
    plain = weave(ex, layers(3); sym_prefix = :budget)
    @test budget_same(weave(ex, snapshot), plain)
    @test budget_same(weave(ex, snapshot; max_output_nodes = sizes[3]), plain)
    @test budget_same(preview_weave(ex, snapshot; max_output_nodes = sizes[3]).after, plain)
    for strict in (true, false)
        runs[] = 0
        records = WeaveDiagnostic[]
        @test_throws "max_output_nodes = 5 exceeded" weave(
            ex,
            snapshot;
            strict,
            diagnostics = records,
            max_output_nodes = 5
        )
        @test runs[] == 1
        @test last(records).kind === :output_limit
    end
    for detail in (:full, :generated, :summary)
        failure = try_preview_weave(ex, snapshot; detail, max_output_nodes = 5)
        @test failure isa PreviewFailure
        @test failure.stage === :weave
    end
    bex = Meta.parseall("save(x) = x\nsave(1)\nsave(2)\n")
    bundle = ExpectBundleProvider.bundle()
    bundle_plain = weave(bex, bundle; sym_prefix = :budget)
    @test budget_same(
        weave(
            bex,
            bundle;
            sym_prefix = :budget,
            max_output_nodes = budget_count(bundle_plain)
        ),
        bundle_plain
    )
    @test budget_same(
        preview_weave(
            bex,
            bundle;
            sym_prefix = :budget,
            max_output_nodes = budget_count(bundle_plain)
        ).after,
        bundle_plain
    )
    @test_throws "max_output_nodes" weave(bex, bundle; max_output_nodes = 3)
    for detail in (:full, :generated, :summary)
        @test_throws "max_output_nodes" preview_weave(
            bex,
            bundle;
            detail,
            max_output_nodes = 3
        )
    end

    # Prepared inspection contexts take no limit.
    context = prepare_inspection_context(ex)
    @test_throws MethodError preview_weave(context, snapshot; max_output_nodes = 5)
end

@testset "Expected match counts beyond Int are bounded" begin
    ex = Expr(:block, :(identity(1)))
    aspects = [
        Aspect(
            @PointcutCallFunction(:identity),
            @AdviceBefore(jp -> :(() -> nothing));
            name = :one
        )
    ]
    huge = big(2)^70
    for count in (huge, 2:huge, huge:huge, UInt128(huge))
        err = try
            weave(ex, aspects; expect_matches = Dict(:one => count))
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test occursin("selected 1", err.msg)
    end
    @test weave(ex, aspects; expect_matches = Dict(:one => 1:huge)) isa Expr
end

@testset "Output limits count nested QuoteNodes" begin
    payload = Expr(:call, :f, Expr(:call, :g, 1))
    for depth in (2, 3, 1000)
        quoted = payload
        for _ = 1:depth
            quoted = QuoteNode(quoted)
        end
        input = Expr(:toplevel, quoted, quoted, Expr(:line, 1))
        @test AspectWeaver.Weaving.bounded_expr_count(input, 10) == 5
        @test AspectWeaver.Weaving.bounded_expr_count(input, 2) == 3
    end
    input = Expr(:toplevel, QuoteNode(QuoteNode(payload)))
    @test_throws ArgumentError weave(input, Aspect[]; max_output_nodes = 2)
    @test budget_count(weave(input, Aspect[]; max_output_nodes = 3)) == 3
end

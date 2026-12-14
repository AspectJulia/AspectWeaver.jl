plain_report_value(::Union{Nothing, Bool, Int, String}) = true
plain_report_value(value::NamedTuple) = all(plain_report_value, values(value))
plain_report_value(value::AbstractVector) = all(plain_report_value, value)
plain_report_value(value::Dict{String, Int}) = true
plain_report_value(_) = false

@testset "Report data for selection results" begin
    pc = PC(:call_function; pattern = :identity)
    input = Meta.parseall("f(identity(1))\nidentity(2)"; filename = "report-source.jl")
    saved = deepcopy(input)
    data = report_data(select_joinpoints(input, pc & RuntimeIf(:allowed)))
    @test input == saved
    @test plain_report_value(data)
    @test data.schema_version == 2
    @test data.report == "selection"
    @test data.status == "success"
    @test data.runtime_validation == "not_run"
    @test data.selection_scope == "static_candidates"
    @test data.generators_ran === false
    @test data.selected_count == 2
    occurrence = data.occurrences[1]
    @test occurrence.kind == "call"
    @test occurrence.expression_type == "AspectWeaver.Weaving.FunctionCallNode"
    @test occurrence.location.file == "report-source.jl"
    @test occurrence.location.line == 1
    @test occurrence.location.position isa Vector{Int}
    @test all(o -> o.runtime_guarded, data.occurrences)
    @test !only(report_data(select_joinpoints(:(identity(1)), pc)).occurrences).runtime_guarded

    malformed = Expr(:block, Expr(:function, :unsupported, Expr(:block)), :(identity(1)))
    tolerant = report_data(select_joinpoints(malformed, pc; strict = false))
    @test plain_report_value(tolerant)
    record = only(tolerant.diagnostics)
    @test record.code == "unsupported"
    @test record.exception_type == "ArgumentError"
    @test !isempty(record.message)
    @test record.aspect_index === nothing && record.aspect_name === nothing
end

@testset "Report data for support inspection stages" begin
    pc = PC(:call_function; pattern = :identity)
    data = report_data(inspect_support(:(identity(1)), [@PointcutXPath("//*["), pc]))
    @test plain_report_value(data)
    @test data.report == "support"
    @test data.status == "error"
    @test data.stages.preparation == (status = "success", failure = nothing)
    @test data.stages.indexing.status == "success"
    bad, good = data.selections
    @test bad.status == "error"
    @test bad.failure.stage == "selection"
    @test bad.failure.selector_index == 1
    @test bad.failure.exception_type == "EzXML.XMLError"
    @test bad.selected_count === nothing && bad.occurrences === nothing
    @test good.status == "success" && good.failure === nothing
    @test good.selected_count == 1
    @test only(good.occurrences).location.position == [1]

    ok = report_data(inspect_support(:(identity(1)), [pc]))
    @test ok.status == "success"
    mktempdir() do dir
        failed = report_data(inspect_support(:(include("missing.jl")), [pc]; dir))
        @test plain_report_value(failed)
        @test failed.status == "error"
        @test failed.stages.preparation.status == "error"
        @test failed.stages.preparation.failure.exception_type == "SystemError"
        @test failed.stages.indexing == (status = "not_run", failure = nothing)
        @test only(failed.selections).status == "not_run"
        @test only(failed.selections).selected_count === nothing
    end
end

@testset "Report data for previews and diagnostics" begin
    pc = PC(:call_function; pattern = :identity)
    advice = @AdviceBefore(_ -> :(() -> nothing))
    aspects = [
        Aspect(pc & RuntimeIf(:allowed), advice; name = :guarded),
        Aspect(PC(:call_function; pattern = :other), advice)
    ]
    input = :(identity(1))
    preview = preview_weave(input, aspects; call_scope = :complete)
    data = report_data(preview; aspects)
    @test plain_report_value(data)
    @test data.report == "preview"
    @test data.generators_ran === true && data.program_evaluated === false
    @test data.runtime_validation == "not_run"
    @test data.changed === true
    @test data.summary.selected_count == 1
    @test data.summary.applied_count == 1
    @test data.summary.kinds == Dict("matched" => 1, "no_match" => 1)
    guarded, other = data.aspects
    @test guarded.aspect_name == "guarded"
    @test guarded.registration_index == 1
    @test guarded.selected_count == 1 && guarded.applied_count == 1
    @test only(guarded.occurrences).runtime_guarded
    @test other.aspect_name === nothing
    @test other.selected_count == 0 && other.applied_count == 0
    @test [record.code for record in data.diagnostics] == ["matched", "no_match"]
    @test data.diagnostics[1].aspect_name == "guarded"
    @test data.diagnostics[1].advices == ["before"]

    unnamed = report_data(preview)
    @test all(selection -> selection.aspect_name === nothing, unnamed.aspects)
    snapshot = inspect_aspects(aspects)
    @test report_data(
        preview_weave(input, snapshot; call_scope = :complete);
        aspects = snapshot
    ).aspects[1].aspect_name == "guarded"
    @test_throws ArgumentError report_data(preview; aspects = aspects[1:1])

    records = report_data(preview.diagnostics; aspects)
    @test plain_report_value(records)
    @test records.report == "diagnostics"
    @test records.summary == data.summary
    @test records.diagnostics == data.diagnostics
    @test report_data(WeaveDiagnostic[]).diagnostics == []
end

@testset "Reports aggregate current diagnostics without changing occurrence totals" begin
    aspect = Aspect(PC(:call_function), @AdviceBefore(_ -> :(() -> nothing)))
    preview = preview_weave(:(identity(1)), [aspect])
    original = deepcopy(preview)
    push!(preview.diagnostics, first(preview.diagnostics))
    push!(
        preview.diagnostics,
        WeaveDiagnostic(
            :unsupported,
            1,
            50,
            40,
            Symbol[],
            JoinPointLocation[],
            "issue",
            nothing
        )
    )
    data = report_data(preview)
    @test data.summary.selected_count == 2
    @test data.summary.applied_count == 2
    @test data.summary.issue_count == 1
    @test only(data.aspects).selected_count == 1
    @test only(data.aspects).applied_count == 2
    difference = only(diff_previews(original, preview).aspects)
    @test difference.selected == (old = 1, new = 2, delta = 1)
    @test difference.applied == (old = 1, new = 2, delta = 1)
    @test difference.issues == (old = 0, new = 1, delta = 1)
end

@testset "Report data for each preview detail" begin
    pc = PC(:call_function; pattern = :identity)
    advice = @AdviceBefore(_ -> :(() -> nothing))
    aspects = [
        Aspect(pc, advice; name = :trace),
        Aspect(PC(:call_function; pattern = :other), advice)
    ]
    input = :(identity(1))
    full = report_data(preview_weave(input, aspects; call_scope = :complete); aspects)
    @test full.detail == "full"
    @test full.changed === true
    @test only(full.aspects[1].occurrences).kind == "call"
    @test !haskey(full.aspects[1], :issue_count)

    generated = report_data(
        preview_weave(input, aspects; call_scope = :complete, detail = :generated);
        aspects
    )
    @test plain_report_value(generated)
    @test generated.detail == "generated"
    @test generated.changed === nothing
    @test generated.aspects === nothing
    @test generated.summary == full.summary
    @test generated.diagnostics == full.diagnostics

    preview = preview_weave(input, aspects; call_scope = :complete, detail = :summary)
    counts = report_data(preview; aspects)
    @test plain_report_value(counts)
    @test counts.detail == "summary"
    @test counts.changed === nothing
    @test counts.summary == full.summary
    @test counts.diagnostics == full.diagnostics
    trace, other = counts.aspects
    @test trace.aspect_name == "trace" && other.aspect_name === nothing
    @test (trace.selected_count, trace.applied_count, trace.issue_count) == (1, 1, 0)
    @test (other.selected_count, other.applied_count, other.issue_count) == (0, 0, 0)
    @test trace.registration_index == 1
    @test trace.occurrences === nothing
    @test report_data(preview).aspects[1].aspect_name === nothing
    @test_throws ArgumentError report_data(preview; aspects = aspects[1:1])
end

json_text(value) = sprint(AspectWeaver.Tools.json_write, value)

@testset "Report JSON encoding of values" begin
    @test json_text(nothing) == "null"
    @test json_text(true) == "true" && json_text(false) == "false"
    @test json_text(-12) == "-12"
    @test json_text(UInt8(7)) == "7"
    @test json_text(big(10)^20) == "100000000000000000000"
    @test json_text(2.5) == "2.5"
    @test json_text(0.1) == "0.1"
    @test json_text(-0.0) == "-0.0"
    @test json_text(1.0e-5) == "1.0e-5"
    @test json_text(1.0e20) == "1.0e20"
    @test json_text(0.1f0) == "0.1"
    @test json_text(1.0f-5) == "1.0e-5"
    @test json_text(Float16(1.5)) == "1.5"
    for value in (NaN, Inf, -Inf, NaN32, Inf16)
        @test_throws ArgumentError json_text(value)
    end

    @test json_text("plain") == "\"plain\""
    @test json_text("q\"b\\s/") == "\"q\\\"b\\\\s/\""
    @test json_text("a\nb\tc\rd\0e\u1f") == "\"a\\u000ab\\u0009c\\u000dd\\u0000e\\u001f\""
    @test json_text("é→\u7f 😀") == "\"é→\u7f 😀\""
    @test json_text(SubString("xyz", 2)) == "\"yz\""
    @test_throws ArgumentError json_text(String([0xff]))
    @test json_text(:sym) == "\"sym\""

    @test json_text((b = 1, a = nothing, c = (;))) == """{"b":1,"a":null,"c":{}}"""
    @test json_text(Dict("b" => 1, :a => 2, "a\"" => 3)) == """{"a":2,"a\\"":3,"b":1}"""
    @test json_text(Dict{String, Int}()) == "{}"
    @test_throws ArgumentError json_text(Dict(1 => 2))
    @test_throws ArgumentError json_text(Dict("a" => 1, :a => 2))
    @test json_text(Any[1, "x", nothing, [true]]) == """[1,"x",null,[true]]"""
    @test json_text((1, :b, 2.5)) == """[1,"b",2.5]"""
    @test json_text(Int[]) == "[]" && json_text(()) == "[]"
    for value in (1 // 2, 'c', :(x + 1), big(1.0), (a = [1 // 2],))
        @test_throws ArgumentError json_text(value)
    end
end

@testset "Report JSON for every result kind" begin
    header(report) =
        """"schema_version":2,"report":"$report",""" *
        """"selection_scope":"static_candidates","runtime_validation":"not_run\""""
    location(file, position) =
        """{"file":$file,"line":$(file == "null" ? "null" : 1),""" *
        """"position":[$position],"attributes":[]}"""
    occurrence(file, position) =
        """{"id":1,"path":"/call[@name='identity'][@argc='1']","kind":"call",""" *
        """"expression_type":"AspectWeaver.Weaving.FunctionCallNode",""" *
        """"location":$(location(file, position)),"runtime_guarded":false}"""
    pc = PC(:call_function; pattern = :identity)

    input = Meta.parseall("identity(1)"; filename = "dir\\a\"b\tc\u1fé.jl")
    result = select_joinpoints(input, pc)
    text = report_json(result)
    @test text ==
          "{" *
          header("selection") *
          """,\"generators_ran":false,"status":"success","selected_count":1,""" *
          """"occurrences":[$(occurrence("\"dir\\\\a\\\"b\\u0009c\\u001fé.jl\"", 2))],""" *
          """"diagnostics":[],"included_files":[],"outer_constraints":[]}"""
    io = IOBuffer()
    @test report_json(io, result) === nothing
    @test String(take!(io)) == text

    support = report_json(inspect_support(:(identity(1)), [pc]))
    stage = """{"status":"success","failure":null}"""
    @test support ==
          "{" *
          header("support") *
          """,\"generators_ran":false,"status":"success",""" *
          """"stages":{"preparation":$stage,"indexing":$stage},""" *
          """"selections":[{"selector_index":1,"status":"success","failure":null,""" *
          """"selected_count":1,"occurrences":[$(occurrence("null", 1))],""" *
          """"guarded_count":0,"outer_constraints":[]}],""" *
          """"diagnostics":[],"included_files":[],"detail":"full"}"""
    failed = report_json(inspect_support(:(identity(1)), [@PointcutXPath("//*[")]))
    @test startswith(failed, "{" * header("support") * """,\"generators_ran":false,""")
    @test occursin(
        """"failure":{"stage":"selection","selector_index":1,""" *
        """"exception_type":"EzXML.XMLError","message":\"""",
        failed
    )
    @test occursin(
        """"selected_count":null,"occurrences":null,"guarded_count":null,"outer_constraints":null}],""",
        failed
    )

    advice = @AdviceBefore(_ -> :(() -> nothing))
    aspects = [Aspect(pc, advice; name = :trace)]
    preview = preview_weave(:(identity(1)), aspects; call_scope = :complete)
    summary =
        """"summary":{"selected_count":1,"applied_count":1,"issue_count":0,""" *
        """"kinds":{"matched":1}}"""
    diagnostic(name) =
        """{"code":"matched","aspect_index":1,"aspect_name":$name,""" *
        """"selected_count":1,"applied_count":1,"advices":["before"],""" *
        """"locations":[$(location("null", 1))],"message":"","exception_type":null}"""
    @test report_json(preview; aspects) ==
          "{" *
          header("preview") *
          """,\"detail":"full","generators_ran":true,"program_evaluated":false,""" *
          """"status":"success","changed":true,$summary,""" *
          """"aspects":[{"aspect_index":1,"registration_index":1,""" *
          """"aspect_name":"trace","selected_count":1,"applied_count":1,""" *
          """"occurrences":[$(occurrence("null", 1))]}],""" *
          """"plans":[{"aspect_index":1,"registration_index":1,"aspect_name":"trace",""" *
          """"occurrence_id":1,"status":"planned","diagnostic":null}],""" *
          """"cflow_entries":[],""" *
          """"diagnostics":[$(diagnostic("\"trace\""))],""" *
          """"introduction_constructors":[]}"""
    counts =
        preview_weave(:(identity(1)), aspects; call_scope = :complete, detail = :summary)
    @test report_json(counts) ==
          "{" *
          header("preview") *
          """,\"detail":"summary","generators_ran":true,"program_evaluated":false,""" *
          """"status":"success","changed":null,$summary,""" *
          """"aspects":[{"aspect_index":1,"registration_index":1,"aspect_name":null,""" *
          """"selected_count":1,"applied_count":1,"issue_count":0,"occurrences":null}],""" *
          """"plans":null,"cflow_entries":null,""" *
          """"diagnostics":[$(diagnostic("null"))],"introduction_constructors":null}"""
    generated =
        preview_weave(:(identity(1)), aspects; call_scope = :complete, detail = :generated)
    @test occursin(""""changed":null,$summary,"aspects":null,""", report_json(generated))

    @test report_json(preview.diagnostics; aspects) ==
          "{" *
          header("diagnostics") *
          ",$summary," *
          """"diagnostics":[$(diagnostic("\"trace\""))]}"""
    @test report_json(WeaveDiagnostic[]) ==
          "{" *
          header("diagnostics") *
          """,\"summary":{"selected_count":0,"applied_count":0,"issue_count":0,""" *
          """"kinds":{}},"diagnostics":[]}"""

    io = IOBuffer()
    @test_throws ArgumentError report_json(io, preview; aspects = Aspect[])
    @test position(io) == 0
end

@testset "Report data for preview plans and control-flow entries" begin
    target = PC(:call_function; pattern = :target)
    before = @AdviceBefore(_ -> :(() -> nothing))
    aspects = [
        Aspect(
            target & CFlowBelow(PC(:execution_function; pattern = :entry)),
            before;
            name = :below
        )
    ]
    input = Meta.parseall("entry() = target(1)\ntarget(2)"; filename = "plan-report.jl")
    data = report_data(preview_weave(input, aspects; call_scope = :complete); aspects)
    @test plain_report_value(data)
    @test [plan.status for plan in data.plans] == ["planned", "planned"]
    @test all(
        plan -> plan.aspect_name == "below" && plan.diagnostic === nothing,
        data.plans
    )
    @test [plan.occurrence_id for plan in data.plans] == [o.id for o in only(data.aspects).occurrences]
    entry = only(data.cflow_entries)
    @test entry.condition == "CFlowBelow" && entry.propagate_tasks === false
    @test entry.status == "applied" && entry.diagnostic === nothing
    @test entry.aspect_name == "below" && entry.registration_index == 1
    @test entry.entry.kind == "function"
    @test entry.entry.location.file == "plan-report.jl"
    @test entry.entry.location.line == 1
    for mode in (:generated, :summary)
        reduced = report_data(
            preview_weave(input, aspects; call_scope = :complete, detail = mode)
        )
        @test reduced.plans === reduced.cflow_entries === nothing
    end
end

# A minimal RFC 8259 reader for the tests: the index after the value at `i`.
json_space(text, i) =
    something(findnext(c -> !(c in (' ', '\t', '\n', '\r')), text, i), ncodeunits(text) + 1)

function json_skip(text, i)
    i = json_space(text, i)
    c = text[i]
    if c == '{' || c == '['
        close = c == '{' ? '}' : ']'
        i = json_space(text, i + 1)
        text[i] == close && return i + 1
        while true
            if c == '{'
                text[i] == '"' || error("object key expected at $i")
                i = json_space(text, json_skip(text, i))
                text[i] == ':' || error("':' expected at $i")
                i += 1
            end
            i = json_space(text, json_skip(text, i))
            text[i] == close && return i + 1
            text[i] == ',' || error("',' expected at $i")
            i += 1
        end
    elseif c == '"'
        i += 1
        while text[i] != '"'
            text[i] < ' ' && error("control character at $i")
            if text[i] == '\\'
                i += 1
                text[i] == 'u' && (i += 4)
            end
            i = nextind(text, i)
        end
        return i + 1
    else
        number =
            r"^(?:-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?|true|false|null)"
        m = match(number, SubString(text, i))
        isnothing(m) && error("value expected at $i")
        return i + ncodeunits(m.match)
    end
end

valid_json(text) =
    try
        json_space(text, json_skip(text, 1)) == ncodeunits(text) + 1
    catch
        false
    end

report_file(f::IncludedFile) =
    (path = f.path, from = f.from, line = f.line, mode = string(f.mode))
report_constraint(c::OuterConstraint) = (
    occurrence_id = c.occurrence_id,
    position = Int[c.position...],
    outer = string(c.outer),
    required = string(c.required),
    transformation = string(c.transformation),
    supported = c.supported,
    message = c.message,
    remedy = c.remedy
)

const REPORT_V1_SUPPORT_KEYS = (
    :schema_version,
    :report,
    :selection_scope,
    :runtime_validation,
    :generators_ran,
    :status,
    :stages,
    :selections,
    :diagnostics
)
const REPORT_V1_SUPPORT_SELECTION_KEYS =
    (:selector_index, :status, :failure, :selected_count, :occurrences)

@testset "Report schema version 2 lists files and outer constraints" begin
    @test valid_json("""{"a":[1,-2.5e3,"x\\u00e9",true,null,{}]}""")
    @test !valid_json("""{"a":1,}""") && !valid_json("[1] 2")
    mktempdir() do dir
        write(joinpath(dir, "views.jl"), "y = Base.@view A[1:2]\nidentity(3)\n")
        mainfile = joinpath(dir, "main.jl")
        source = "identity(1)\ninclude(\"views.jl\")\n"
        input = Meta.parseall(source; filename = mainfile)
        reference = @PointcutReference(:A)
        pc = PC(:call_function; pattern = :identity)

        result = select_joinpoints(input, reference & RuntimeIf(:on); dir)
        data = report_data(result)
        @test plain_report_value(data)
        @test data.schema_version == 2
        @test keys(data) == (
            :schema_version,
            :report,
            :selection_scope,
            :runtime_validation,
            :generators_ran,
            :status,
            :selected_count,
            :occurrences,
            :diagnostics,
            :included_files,
            :outer_constraints
        )
        @test data.included_files == report_file.(included_files(result))
        @test only(data.included_files) == (
            path = normpath(joinpath(dir, "views.jl")),
            from = mainfile,
            line = 2,
            mode = "static"
        )
        @test data.outer_constraints == report_constraint.(outer_constraints(result))
        constraint = only(data.outer_constraints)
        @test constraint.outer == "@view" && constraint.required == "ref"
        @test constraint.transformation == "wrap" && constraint.supported === false
        @test constraint.occurrence_id == only(data.occurrences).id
        @test constraint.position == only(data.occurrences).location.position
        @test constraint.message isa String && constraint.remedy isa String
        text = report_json(result)
        @test valid_json(text)
        @test occursin(""""included_files":[{"path":""", text)
        @test occursin(""""outer_constraints":[{"occurrence_id":""", text)

        selectors = [reference, @PointcutXPath("//*["), pc & RuntimeIf(:on)]
        full = inspect_support(input, selectors; dir)
        support = report_data(full)
        @test plain_report_value(support)
        @test keys(support) == (REPORT_V1_SUPPORT_KEYS..., :included_files, :detail)
        @test support.detail == "full"
        @test support.included_files == report_file.(included_files(full))
        for (row, selection) in zip(support.selections, full.selections)
            @test keys(row) ==
                  (REPORT_V1_SUPPORT_SELECTION_KEYS..., :guarded_count, :outer_constraints)
            if isnothing(selection.result)
                @test row.guarded_count === row.outer_constraints === nothing
            else
                @test row.guarded_count == length(selection.result.guarded)
                @test row.outer_constraints ==
                      report_constraint.(outer_constraints(selection.result))
            end
        end
        @test length(support.selections[1].outer_constraints) == 1
        @test support.selections[2].status == "error"
        @test isempty(support.selections[3].outer_constraints)
        @test support.selections[3].guarded_count == 2
        # The version 1 keys keep the values they had.
        @test support.selections[3].selected_count == 2
        @test support.selections[1].occurrences ==
              report_data(full.selections[1].result).occurrences

        compact = inspect_support(input, selectors; dir, detail = :compact)
        @test report_data(compact) == support
        @test support.selections[1].outer_constraints ==
              report_constraint.(outer_constraints(compact, 1))
        text = report_json(compact)
        @test valid_json(text) && text == report_json(full)
        @test occursin(""""outer_constraints":[{"occurrence_id":""", text)
        @test occursin(""""included_files":[{"path":""", text)

        counts = inspect_support(input, selectors; dir, detail = :counts)
        tally = report_data(counts)
        @test plain_report_value(tally)
        @test keys(tally) == keys(support)
        @test tally.detail == "counts"
        @test tally.included_files ==
              report_file.(included_files(counts)) ==
              support.included_files
        @test (tally.status, tally.stages, tally.diagnostics) ==
              (support.status, support.stages, support.diagnostics)
        for (row, selection, fullrow) in
            zip(tally.selections, counts.selections, support.selections)
            @test keys(row) == keys(fullrow)
            @test row.selected_count ===
                  selection.occurrence_count ===
                  fullrow.selected_count
            @test row.guarded_count === selection.guarded_count === fullrow.guarded_count
            @test (row.selector_index, row.status, row.failure) ==
                  (fullrow.selector_index, fullrow.status, fullrow.failure)
            @test row.occurrences === row.outer_constraints === nothing
        end
        @test valid_json(report_json(counts))
    end
end

@testset "Compact reports share one walk of the prepared AST per report" begin
    T = AspectWeaver.Tools
    input = Expr(:toplevel, :(@view r[1]), :(identity(0)))
    pc = PC(:reference_array)
    compact = inspect_support(input, [pc, pc, PC(:call_function)]; detail = :compact)
    full = inspect_support(input, [pc, pc, PC(:call_function)])
    @test report_data(compact) == report_data(full)
    @test report_json(compact) == report_json(full)
    data = report_data(compact)
    @test length(data.selections[1].outer_constraints) == 1
    @test data.selections[1].outer_constraints == data.selections[2].outer_constraints

    prepared = compact.prepared_input
    occurrences = compact.selections[1].occurrences
    facts = Ref{Any}(nothing)
    expected = outer_constraints(prepared, occurrences)
    @test T.outer_constraints(prepared, occurrences, facts) == expected
    held = facts[]
    @test T.outer_constraints(prepared, occurrences, facts) == expected
    @test facts[] === held
    other = deepcopy(prepared)
    T.outer_constraints(other, occurrences, facts)
    @test facts[][1] === other

    # The prepared AST is public and mutable, so a later report sees a change to it.
    only(filter(a->Meta.isexpr(a, :macrocall), prepared.args)).args[1] = Symbol("@notview")
    @test all(isempty(s.outer_constraints) for s in report_data(compact).selections)
end

@testset "Report schema version 2 reports the parsing stage of a source" begin
    pc = PC(:call_function; pattern = :identity)
    for detail in (:full, :compact, :counts)
        inspection =
            inspect_support_source("identity(1)\n", [pc]; filename = "parsed.jl", detail)
        data = report_data(inspection)
        support = report_data(inspection.support)
        @test plain_report_value(data)
        @test keys(data) == (keys(support)..., :parsing, :incomplete)
        @test data.parsing == (status = "success", failure = nothing)
        @test data.incomplete === false
        @test Base.structdiff(data, NamedTuple{(:parsing, :incomplete)}) == support
        @test data.status == "success"
        text = report_json(inspection)
        @test valid_json(text)
        @test endswith(
            text,
            ""","parsing":{"status":"success","failure":null},"incomplete":false}"""
        )
    end

    unfinished = inspect_support_source("f(", [pc]; filename = "cut.jl")
    data = report_data(unfinished)
    @test plain_report_value(data)
    @test data.status == "error"
    @test data.incomplete === unfinished.incomplete === true
    @test data.parsing.status == "error"
    failure = data.parsing.failure
    @test failure.stage == "parsing"
    @test failure.exception_type == string(unfinished.parsing.failure.exception_type)
    @test failure.message == unfinished.parsing.failure.message
    @test failure.location.file == "cut.jl"
    @test failure.location.position == Int[]
    @test data.stages.preparation == (status = "not_run", failure = nothing)
    @test only(data.selections).status == "not_run"
    @test valid_json(report_json(unfinished))

    broken = report_data(inspect_support_source("x = )", [pc]; detail = :counts))
    @test broken.parsing.status == "error" && broken.incomplete === false
    @test broken.detail == "counts"
end

@testset "Report schema version 2 lists introduction constructors" begin
    source = Meta.parseall(
        """
        module M
        struct S
            x::Int
        end
        end
        """;
        filename = "intro-report.jl"
    )
    fields = Introduction(PC(:struct), target -> IntroducedField(:(y::Int = 0)))
    methods = Introduction(
        PC(:struct; pattern = :S),
        target -> [:(S(x::String) = S(parse(Int, x)))]
    )
    introductions = [fields, methods]
    preview = preview_weave(source; introductions)
    data = report_data(preview)
    @test plain_report_value(data)
    @test last(keys(data)) == :introduction_constructors
    expected = [
        (
            registration_index = plan.registration_index,
            target = String[string(part) for part in plan.target],
            kind = string(plan.kind),
            signature = string(plan.signature),
            calls = isnothing(plan.calls) ? nothing : string(plan.calls),
            keys = plan.keys,
            guarded = plan.guarded,
            status = string(plan.status)
        ) for plan in preview.introduction_constructors
    ]
    @test data.introduction_constructors == expected
    untyped, typed, introduced = data.introduction_constructors
    @test untyped.target == ["M", "S"]
    @test untyped.kind == "original_arity" && untyped.signature == "S(x)"
    @test untyped.calls == "S(x, y)" && untyped.status == "planned"
    @test typed.signature == "S(x::Int)" && typed.guarded === true
    @test introduced.kind == "introduced" && introduced.calls === nothing
    @test introduced.registration_index == 2
    text = report_json(preview)
    @test valid_json(text)
    @test occursin(
        """"introduction_constructors":[{"registration_index":1,"target":["M","S"],""",
        text
    )
    for mode in (:generated, :summary)
        reduced = report_data(preview_weave(source; introductions, detail = mode))
        @test reduced.introduction_constructors === nothing
    end
    @test report_data(preview_weave(source)).introduction_constructors == []
end

struct ComparisonReportPoison end
Base.show(::IO, ::ComparisonReportPoison) = error("payload show")
Base.show(::IO, ::MIME"text/plain", ::ComparisonReportPoison) = error("payload display")
Base.repr(::ComparisonReportPoison) = error("payload repr")
Base.display(::ComparisonReportPoison) = error("payload display")
Base.iterate(::ComparisonReportPoison, args...) = error("payload iteration")

@testset "Completed comparison reports project flags without payload access" begin
    runs = Ref(0)
    setup = _ -> (runs[] += 1)
    minimal = compare_woven(:(identity(1)), Aspect[]; setup)
    expected = (
        schema_version = 1,
        report = "behavior_comparison",
        program_evaluated = true,
        runtime_validation = "observations_compared",
        matched = true,
        mismatch_count = 0,
        observations = [
            (name = n, matched = true) for n in ["value", "value_type", "exception"]
        ],
        native = (threw = false,),
        woven = (threw = false,)
    )
    @test report_data(minimal) == expected
    @test plain_report_value(report_data(minimal))
    @test report_json(minimal) ==
          "{\"schema_version\":1,\"report\":\"behavior_comparison\",\"program_evaluated\":true,\"runtime_validation\":\"observations_compared\",\"matched\":true,\"mismatch_count\":0,\"observations\":[{\"name\":\"value\",\"matched\":true},{\"name\":\"value_type\",\"matched\":true},{\"name\":\"exception\",\"matched\":true}],\"native\":{\"threw\":false},\"woven\":{\"threw\":false}}"
    @test runs[] == 2
    runs[] = 0
    mismatch = compare_woven(
        :(
            begin
                nothing
            end
        ),
        Aspect[];
        setup,
        run = (_, side) -> side,
        compare = (:value,)
    )
    same_exception = compare_woven(:(error("same")), Aspect[])
    runs[] = 0
    different_exception = compare_woven(
        :(
            begin
                nothing
            end
        ),
        Aspect[];
        setup,
        run = (_, side) ->
            throw(side == 1 ? ArgumentError("native") : ErrorException("woven"))
    )
    empty = compare_woven(:(
        begin
            nothing
        end
    ), Aspect[]; compare = ())
    @test !report_data(mismatch).matched
    @test report_data(mismatch).observations == [(name = "value", matched = false)]
    @test report_data(mismatch).mismatch_count == 1
    @test report_data(same_exception).matched
    @test !report_data(different_exception).matched
    @test isempty(report_data(empty).observations)
    @test report_data(empty).mismatch_count == 0
    poison = ComparisonReportPoison()
    cyclic = Any[poison]
    push!(cyclic, cyclic)
    observations = [
        ObservationComparison(Symbol("雪\"\n"), false, poison, cyclic),
        ObservationComparison(:counts, true, cyclic, poison)
    ]
    record = (
        threw = true,
        value = poison,
        exception = cyclic,
        state = poison,
        events = cyclic,
        scope = poison,
        callback = poison,
        args = cyclic
    )
    raw = BehaviorComparison(
        true,
        observations,
        record,
        merge(record, (threw = false,)),
        cyclic
    )
    data = report_data(raw)
    @test data.matched === true
    @test data.mismatch_count == 1
    @test data.observations ==
          [(name = "雪\"\n", matched = false), (name = "counts", matched = true)]
    @test data.native == (threw = true,)
    @test data.woven == (threw = false,)
    @test keys(data) == keys(expected)
    @test !hasproperty(data, :selection_scope)
    for result in (minimal, mismatch, same_exception, different_exception, empty, raw)
        text = report_json(result)
        @test valid_json(text)
        io = IOBuffer()
        @test report_json(io, result) === nothing
        @test String(take!(io)) == text
    end
    @test runs[] == 2
    for native in ((;), (threw = 1,), (threw = poison,)), woven in (false, true)
        bad = BehaviorComparison(
            false,
            observations,
            woven ? (threw = false,) : native,
            woven ? native : (threw = false,),
            poison
        )
        io = IOBuffer()
        write(io, "retained")
        @test_throws Exception report_data(bad)
        @test_throws Exception report_json(bad)
        @test_throws Exception report_json(io, bad)
        @test String(take!(io)) == "retained"
    end
    invalid_name = Symbol(String(UInt8[0xff]))
    bad_encoding = BehaviorComparison(
        true,
        [ObservationComparison(invalid_name, true, poison, poison)],
        (threw = false,),
        (threw = false,),
        poison
    )
    io = IOBuffer()
    write(io, "retained")
    @test_throws ArgumentError report_json(io, bad_encoding)
    @test String(take!(io)) == "retained"
end

@testset "Event order postchecks preserve completed report bytes" begin
    result = compare_woven(
        :(
            begin
                push!(log, :finish)
                1
            end
        ),
        Aspect[];
        setup = :(log = Symbol[]),
        events = :log,
        compare = (:value,)
    )
    before_data, before_json = report_data(result), report_json(result)
    @test !check_event_order(result, [(:audit, :finish)]).passed
    @test report_data(result) == before_data
    @test report_json(result) == before_json
    @test result.matched
    @test before_data.schema_version == 1
    @test keys(before_data) == (
        :schema_version,
        :report,
        :program_evaluated,
        :runtime_validation,
        :matched,
        :mismatch_count,
        :observations,
        :native,
        :woven
    )
    @test !hasproperty(before_data, :event_order)
end

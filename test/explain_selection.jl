module ExplainSelectionTests

using AspectWeaver
using Test

plain_explain_value(::Union{Nothing, Bool, Int, String}) = true
plain_explain_value(value::NamedTuple) = all(plain_explain_value, values(value))
plain_explain_value(value::AbstractVector) = all(plain_explain_value, value)
plain_explain_value(_) = false

explain_include(x) = Meta.isexpr(x, :call) && length(x.args) == 2 && x.args[1] === :include

"""A package source file without its own includes."""
function explain_source(parts...)
    file = joinpath(pkgdir(AspectWeaver), "src", parts...)
    function strip(x)
        x isa Expr || return x
        x.head in (:quote, :inert) && return x
        Expr(x.head, (strip(a) for a in x.args if !explain_include(a))...)
    end
    strip(Meta.parseall(read(file, String); filename = file))
end

const EXPLAIN_SYNTAX = quote
    module Outer
    module Inner
    @attr hot f(x) = push!(xs, @attr(cold, g(x)))
    @attr hot y = a.b[1] + c[2, 3]
    function work(a, b::Int = 2; k...)
        a .+= b
        s.f = a |> h |> length
        t, u = a
        z::Int = 3
        x = get(d, s.t, 0)
        w[1] = map(xs) do v
            v * 2
        end
        for i = 1:3, j in a
            k += i
        end
        m = [g(i) for i in a if i > 0]
        n = (x -> x + 1)(2)
        o = function (v)
            v
        end
        x .= f.(a) .+ 1
        return a
    end
    struct S{T}
        x::T
    end
    mutable struct M
        y
    end
    end
    baremodule Bare
    q() = 1
    end
    end
end

const EXPLAIN_SELECT_FILE =
    joinpath(pkgdir(AspectWeaver), "src", "weaving", "epath", "select.jl")

struct OpaquePointcut <: Pointcut end
AspectWeaver.Weaving.to_xpath(::OpaquePointcut) = "//call"

function explain_pointcuts()
    call = PC(:call_function)
    named = PC(:execution_function)
    leaves = Pointcut[
        call,
        PC(:call_function; pattern = :push!),
        PC(:call_function; pattern = "get"),
        PC(:call_function; pattern = :isnothing, argc = 1),
        PC(:call_function; argc = 2),
        named,
        PC(:execution_function; pattern = :work),
        PC(:execution_function; pattern = "match"),
        PC(:execution_function; args = ArgumentSpec[]),
        PC(:execution_function; args = [AType(:WalkPlan, :plan), AType(:Pointcut)]),
        PC(:execution_function; pattern = :work, args = [AAny(:a), AType(:Int)]),
        PC(:execution_function; args = [AType(:Int, :x)]),
        PC(:execution_do_block),
        PC(:execution_arrow; args = [AAny(:x)]),
        PC(:execution_anonymous_function),
        PC(:assignment),
        PC(:assignment; pattern = :z, type = :Int),
        PC(:assignment; type = :Int),
        PC(:assignment_array),
        PC(:assignment_struct; pattern = "s"),
        PC(:reference; pattern = :a),
        PC(:reference_array),
        PC(:reference_struct; pattern = "s"),
        PC(:update_assignment),
        PC(:update_assignment; pattern = :k, op = :+),
        PC(:for),
        PC(:for; iterc = 2),
        PC(:generator; iterc = 1),
        PC(:module; pattern = :Inner),
        PC(:module; notbare = false),
        PC(:struct),
        PC(:struct; mutable = true, pattern = "M")
    ]
    composed = Pointcut[
        call&Tagged(:hot),
        call&Tagged(:cold),
        PC(:call_function; pattern = :push!)|PC(:assignment),
        PC(:call_function; pattern = "get")&PC(:call_function; argc = 3),
        call&Within(named),
        PC(:reference)&Within(PC(:execution_function; pattern = :work))&NamePrefix("a"),
        (call|PC(:assignment))&Within(PC(:module; pattern = :Inner)),
        PC(:module)&ModulePath((:Outer, :Inner)),
        call&Broadcasting(),
        PC(:assignment)&Broadcasting(false),
        call&Within(named)&Within(PC(:module)),
        (PC(:call_function; pattern = :length)&Within(named))|(PC(:for)&Within(
            PC(:execution_function; pattern = "plan")
        )),
        call&RuntimeIf(:enabled),
        PC(:execution_function; pattern = :work)&RuntimeArgs(:Int),
        call&CFlow(PC(:execution_function; pattern = :work)),
        (call&RuntimeIf(:enabled))|PC(:assignment),
        PC(:xpath; xpath = "//call[@argc='1']"),
        PC(:xpath; xpath = "//ref")|PC(:assignment),
        OpaquePointcut()&PC(:call_function; argc = 1),
        Except(call, PC(:call_function; pattern = :push!)),
        Except(call&Within(named), call&Tagged(:cold)),
        Except(PC(:assignment)|PC(:reference), PC(:assignment)&Within(PC(:for))),
        Except(call&RuntimeIf(:enabled), PC(:call_function; argc = 1)),
        Except(PC(:execution_function), PC(:execution_function; pattern = "match")),
        Except(call, PC(:xpath; xpath = "//call[@argc='1']")),
        PC(:reference)&Within(Except(named, PC(:execution_function; pattern = :work))),
        call&InSourceFile(EXPLAIN_SELECT_FILE),
        call&InSourceFile(@__FILE__),
        call&AtSource(EXPLAIN_SELECT_FILE; first_line = 100, last_line = 400),
        named&AtSource(EXPLAIN_SELECT_FILE; first_line = 200),
        Except(call, call&AtSource(EXPLAIN_SELECT_FILE; first_line = 1, last_line = 300)),
        named&HasKeyword(:k),
        named&HasKeyword(:k; variadic = true, hasdefault = false),
        named&HasKeyword(:k; variadic = false),
        call&HasKeyword(:k),
        named&HasKeyword(:strict),
        named&HasKeyword(:strict; type = :Bool, hasdefault = true),
        named&HasKeyword(:queries; type = :Int),
        Except(named, named&HasKeyword(:strict)),
        PC(:execution_function; pattern = "select")&HasKeyword(:strict)&Tagged(:hot),
        named&HasWhereUpperBound(:Real),
        named&HasWhereUpperBound(:Tuple; parameter = :T),
        Except(named, named&HasWhereUpperBound(:Pointcut)),
        PC(:reference)&ReferenceKind(:index),
        PC(:reference)&ReferenceKind(:field),
        PC(:reference_array; index_count = 0)&ReferenceKind(:index),
        PC(:assignment)&ReferenceKind(:field),
        Except(PC(:reference), PC(:reference)&ReferenceKind(:field)),
        PC(:reference; pattern = :a)&ReferenceKind(:index)&Tagged(:hot),
        PC(:default_argument),
        PC(:default_argument; owner = "select", keyword = true),
        PC(:default_argument; owner = :explain_selection, parameter = :occurrence),
        PC(:default_argument; parameter = "", keyword = false, position = 2),
        PC(:default_argument)&Within(PC(:execution_function; pattern = "index")),
        Except(PC(:default_argument), PC(:default_argument; keyword = true))
    ]
    vcat(leaves, composed)
end

"""Pointcuts of each explanation part, in the order of `parts`."""
explain_parts(::Pointcut) = Pointcut[]
explain_parts(pc::Union{UnionPointcut, IntersectionPointcut}) = Pointcut[pc.left, pc.right]
explain_parts(pc::ExceptPointcut) = Pointcut[pc.base, pc.exclude]
explain_parts(pc::FilteredPointcut) = Pointcut[pc.base]

function explain_selected(context, pc, memo)
    get!(memo, pc) do
        Set(o.id for o in select_joinpoints(context, pc).occurrences)
    end
end

"""Every part's `matched` is membership in that part's own selection."""
function parts_agree(context, pc, node, id, memo)
    node.matched == (id in explain_selected(context, pc, memo)) || return false
    parts = explain_parts(pc)
    length(parts) == length(node.parts) || return false
    all(parts_agree(context, p, n, id, memo) for (p, n) in zip(parts, node.parts))
end

builtin_explained(pc::Pointcut) =
    !(pc isa Union{AspectWeaver.Weaving.PointcutXPath, OpaquePointcut})
builtin_explained(pc::Union{UnionPointcut, IntersectionPointcut}) =
    builtin_explained(pc.left) && builtin_explained(pc.right)
builtin_explained(pc::ExceptPointcut) =
    builtin_explained(pc.base) && builtin_explained(pc.exclude)
builtin_explained(pc::FilteredPointcut) = builtin_explained(pc.base)

@testset "Explanations agree with the selector on every occurrence" begin
    inputs = (
        EXPLAIN_SYNTAX,
        explain_source("weaving", "epath", "select.jl"),
        explain_source("weaving", "epath", "findpath.jl"),
        explain_source("weaving", "pointcut", "conditions.jl"),
        explain_source("tools", "report.jl")
    )
    checked = 0
    for input in inputs
        context = prepare_inspection_context(input; strict = false)
        memo = IdDict{Pointcut, Set{Int}}()
        for pc in explain_pointcuts()
            selection = select_joinpoints(context, pc)
            selected = explain_selected(context, pc, memo)
            result = explain_selection(context, pc)
            @test result.report == "selection_explanation"
            @test result.selected_count == length(selection.occurrences)
            @test result.occurrence_count == length(result.occurrences)
            @test [o.id for o in result.occurrences] == 1:result.occurrence_count
            @test all(o -> o.selected == (o.id in selected), result.occurrences)
            @test all(
                o -> o.runtime_guarded == (o.id in selection.guarded),
                result.occurrences
            )
            @test all(
                o -> parts_agree(context, pc, o.explanation, o.id, memo),
                result.occurrences
            )
            builtin_explained(pc) && @test all(o -> o.explained, result.occurrences)
            checked += length(result.occurrences)
        end
    end
    @test checked > 10_000
end

@testset "Explanations are plain data and name the failing check" begin
    context = prepare_inspection_context(EXPLAIN_SYNTAX)
    pc = PC(:call_function; pattern = :push!, argc = 1)
    target =
        only(select_joinpoints(context, PC(:call_function; pattern = :push!)).occurrences)
    result = explain_selection(context, pc; occurrence = target)
    @test plain_explain_value(result)
    @test result.schema_version == 1
    @test result.runtime_validation == "not_run"
    @test !result.generators_ran
    row = only(result.occurrences)
    @test row.id == target.id && !row.selected && row.explained
    @test row.reason == "not selected: argc expected 1, found 2"
    @test row.explanation.form == "leaf"
    @test [c.check for c in row.explanation.checks] == ["kind", "name", "argc"]
    @test [c.status for c in row.explanation.checks] == ["passed", "passed", "failed"]
    @test explain_selection(context, pc; occurrence = target.id) == result
    @test :explain_selection in names(AspectWeaver)

    @test_throws ArgumentError explain_selection(context, pc; occurrence = 0)
    other = only(select_joinpoints(:(f(1)), PC(:call_function)).occurrences)
    @test_throws ArgumentError explain_selection(context, pc; occurrence = other)
end

@testset "Explanation targets must retain their source file and line" begin
    pc = PC(:call_function; pattern = :f)
    context_at(file, line) = prepare_inspection_context(
        Meta.parseall(repeat("\n", line - 1) * "f(1)"; filename = file)
    )
    context = context_at("explain-local.jl", 1)
    target = only(select_joinpoints(context, pc).occurrences)
    expected = explain_selection(context, pc; occurrence = target)
    @test explain_selection(context, pc; occurrence = target.id) == expected
    @test explain_selection(context, pc; occurrence = deepcopy(target)) == expected

    for (file, line) in (("explain-other.jl", 1), ("explain-local.jl", 4))
        other_context = context_at(file, line)
        other = only(select_joinpoints(other_context, pc).occurrences)
        @test other.id == target.id
        @test other.path == target.path
        @test other.kind == target.kind
        @test other.expression_type == target.expression_type
        @test other.location.position == target.location.position
        @test_throws ArgumentError explain_selection(context, pc; occurrence = other)
    end
end

@testset "Unions, intersections and conditions report each part" begin
    context = prepare_inspection_context(EXPLAIN_SYNTAX)
    cold = only(
        select_joinpoints(context, PC(:call_function; pattern = :g) & Tagged(:cold)).occurrences
    )
    union = PC(:assignment) | PC(:call_function; pattern = :g)
    row = only(explain_selection(context, union; occurrence = cold).occurrences)
    @test row.selected && row.explanation.form == "union"
    @test row.explanation.branch == "right"

    scoped = PC(:call_function; pattern = :g) & Within(PC(:module; pattern = :Inner))
    filtered = explain_selection(context, scoped & Tagged(:hot); occurrence = cold)
    node = only(filtered.occurrences).explanation
    @test node.form == "filtered" && !node.matched
    within, tagged = node.checks
    @test within.check == "Within" && within.status == "passed"
    @test within.actual isa Int
    @test tagged == (check = "Tagged", status = "failed", expected = "hot", actual = "cold")
    @test only(filtered.occurrences).reason ==
          "not selected: Tagged expected hot, found cold"

    both = PC(:call_function; pattern = :g) & PC(:call_function; argc = 3)
    node = only(explain_selection(context, both; occurrence = cold).occurrences).explanation
    @test node.form == "intersection" && node.branch == "left" && !node.matched
    @test only(explain_selection(context, both; occurrence = cold).occurrences).reason ==
          "not selected: argc expected 3, found 1"
end

@testset "Except reports base and exclusion" begin
    context = prepare_inspection_context(EXPLAIN_SYNTAX)
    cold = only(
        select_joinpoints(context, PC(:call_function; pattern = :g) & Tagged(:cold)).occurrences
    )
    exclude = PC(:call_function) & Tagged(:cold)
    pc = Except(PC(:call_function), exclude)
    row = only(explain_selection(context, pc; occurrence = cold).occurrences)
    @test !row.selected && row.explained
    @test row.explanation.form == "except" && row.explanation.branch == "both"
    @test [p.pointcut for p in row.explanation.parts] == [string(PC(:call_function)), string(exclude)]
    @test row.reason == "not selected: excluded by $(string(exclude))"
    row = only(
        explain_selection(
            context,
            Except(PC(:call_function), PC(:call_function; pattern = :h));
            occurrence = cold
        ).occurrences
    )
    @test row.selected && row.explanation.branch == "left"
    absent = Except(PC(:call_function; pattern = :h), exclude)
    row = only(explain_selection(context, absent; occurrence = cold).occurrences)
    @test !row.selected && row.explanation.branch == "right"
    @test row.reason == "not selected: name expected == h, found g"
    @test plain_explain_value(explain_selection(context, pc))
end

@testset "Runtime and unexplainable parts say so" begin
    context = prepare_inspection_context(EXPLAIN_SYNTAX)
    target = first(select_joinpoints(context, PC(:call_function; argc = 1)).occurrences)
    row = only(
        explain_selection(
            context,
            PC(:call_function; argc = 1) & RuntimeIf(:enabled);
            occurrence = target
        ).occurrences
    )
    @test row.selected && row.runtime_guarded
    @test only(row.explanation.checks).status == "runtime"
    @test row.reason == "selected; runtime conditions are decided at run time"
    row = only(
        explain_selection(
            context,
            PC(:call_function; argc = 1) & RuntimeTarget(:(Base.sin));
            occurrence = target
        ).occurrences
    )
    @test row.selected && row.runtime_guarded
    check = only(row.explanation.checks)
    @test check.check == "RuntimeTarget" && check.status == "runtime"
    @test occursin("Base.sin", check.expected)
    @test row.reason == "selected; runtime conditions are decided at run time"
    provider = Module(:ExplainProvider53)
    bound = PC(:call_function; argc = 1) & RuntimeIf(GlobalRef(provider, :enabled))
    row = only(explain_selection(context, bound; occurrence = target).occurrences)
    @test row.selected && row.runtime_guarded
    check = only(row.explanation.checks)
    @test check.check == "RuntimeIf" && check.status == "runtime"
    @test occursin("GlobalRef(", check.expected) && occursin(":enabled", check.expected)
    @test row.reason == "selected; runtime conditions are decided at run time"
    @test target.id in select_joinpoints(context, bound).guarded

    row = only(
        explain_selection(
            context,
            PC(:xpath; xpath = "//call[@argc='1']");
            occurrence = target
        ).occurrences
    )
    @test row.selected && !row.explained
    @test row.explanation.form == "custom" && !isnothing(row.explanation.note)
end


@testset "Mixed keyword conditions name each failed condition and its reason" begin
    source = quote
        function mixed(; x::Int, y::String)
            x
        end
    end
    context = prepare_inspection_context(source)
    target = only(
        select_joinpoints(context, PC(:execution_function; pattern = :mixed)).occurrences
    )
    spec(name, type) = "kw($name, s:$type, variadic=false, default=false)"
    cases = (
        # The named condition fails its own declaration, not the one at its place.
        [KAAny(nothing), KAType(:Float64, :x)] =>
            [("argument 2 type", "s:Float64", "s:Int")],
        # The unnamed condition is compared with the declaration the named one leaves.
        [KAType(:Float64, nothing), KAAny(:x)] =>
            [("argument 1 type", "s:Float64", "s:String")],
        # No declaration has the name.
        [KAAny(nothing), KAAny(:z)] => [("argument 2 name", "z", nothing)],
        # No remaining declaration accepts either unnamed condition.
        [KAType(:Float64, nothing), KAType(:Float64, nothing)] => [
            (
                "argument 1 keyword",
                spec("_", "Float64"),
                spec("x", "Int") * ", " * spec("y", "String")
            ),
            (
                "argument 2 keyword",
                spec("_", "Float64"),
                spec("x", "Int") * ", " * spec("y", "String")
            )
        ],
        # Both accept only `x`; the second finds it taken.
        [KAType(:Int, nothing), KAType(:Int, nothing)] => [(
            "argument 2 keyword",
            spec("_", "Int"),
            spec("x", "Int") * " taken by argument 1"
        )],
        # Named conditions alone keep the explanation by place.
        [KAType(:Float64, :x), KAAny(:y)] =>
            [("argument 1 type", "s:Float64", "s:Int")]
    )
    for (args, expected) in cases
        pc = PC(:execution_function; pattern = :mixed, args = args)
        @test isempty(select_joinpoints(context, pc).occurrences)
        row = only(explain_selection(context, pc; occurrence = target).occurrences)
        @test !row.selected && row.explained
        @test plain_explain_value(row)
        failed = [
            (c.check, c.expected, c.actual) for
            c in row.explanation.checks if c.status == "failed"
        ]
        @test failed == expected
        check, want, found = first(expected)
        @test row.reason ==
              "not selected: $check expected $want, found $(something(found, "nothing"))"
    end
    pc =
        PC(:execution_function; pattern = :mixed, args = [KAAny(nothing), KAType(:Int, :x)])
    row = only(explain_selection(context, pc; occurrence = target).occurrences)
    @test row.selected && row.explained
    @test row.explanation.checks[end] ==
          (check = "arguments", status = "passed", expected = nothing, actual = nothing)
end


@testset "A missing declaration name is shown as nothing, not as the empty name" begin
    context = prepare_inspection_context(quote
        function unnamed(::Int)
            1
        end
    end)
    target = only(
        select_joinpoints(context, PC(:execution_function; pattern = :unnamed)).occurrences
    )
    pc = PC(:execution_function; pattern = :unnamed, args = [AAny(:a)])
    row = only(explain_selection(context, pc; occurrence = target).occurrences)
    @test !row.selected && row.explained
    @test row.explanation.checks[end] ==
          (check = "argument 1 name", status = "failed", expected = "a", actual = nothing)
    @test row.reason == "not selected: argument 1 name expected a, found nothing"
end


@testset "Source file and line conditions show the recorded file and line" begin
    dir = joinpath(pkgdir(AspectWeaver), "virtual-source")
    file = joinpath(dir, "main.jl")
    other = joinpath(dir, "other.jl")
    code = Expr(
        :toplevel,
        LineNumberNode(2, Symbol(joinpath(dir, "sub", "..", "main.jl"))),
        :(f(1)),
        LineNumberNode(4, Symbol(file)),
        :(g(2)),
        LineNumberNode(5, :none),
        :(h(3))
    )
    context = prepare_inspection_context(code)
    # No line node at all: the file and the line are unknown.
    unknown = prepare_inspection_context(:(u(0)))
    calls = PC(:call_function)
    function row(pc, name)
        input = name === :u ? unknown : context
        target =
            only(select_joinpoints(input, PC(:call_function; pattern = name)).occurrences)
        result = explain_selection(input, pc; occurrence = target)
        @test plain_explain_value(result)
        r = only(result.occurrences)
        @test r.explained
        @test r.selected ==
              (r.id in Set(o.id for o in select_joinpoints(input, pc).occurrences))
        r
    end
    condition(r) = only(r.explanation.checks)

    # InSourceFile: the normalized recorded file, or nothing when unknown or relative.
    insource = calls & InSourceFile(file)
    r = row(insource, :f)
    @test r.selected && r.reason == "selected"
    @test condition(r) ==
          (check = "InSourceFile", status = "passed", expected = file, actual = file)
    @test condition(row(insource, :g)).status == "passed"
    r = row(calls & InSourceFile(other), :f)
    @test !r.selected
    @test condition(r) ==
          (check = "InSourceFile", status = "failed", expected = other, actual = file)
    @test r.reason == "not selected: InSourceFile expected $other, found $file"
    for name in (:u, :h)
        r = row(insource, name)
        @test !r.selected
        @test condition(r) ==
              (check = "InSourceFile", status = "failed", expected = file, actual = nothing)
        @test r.reason == "not selected: InSourceFile expected $file, found nothing"
    end

    # AtSource: file and representative line, each shown as nothing when unknown.
    at = calls & AtSource(file; first_line = 3, last_line = 4)
    r = row(at, :g)
    @test r.selected
    @test condition(r) == (
        check = "AtSource",
        status = "passed",
        expected = "$file:3-4",
        actual = "$file:4"
    )
    r = row(at, :f)
    @test !r.selected
    @test condition(r) == (
        check = "AtSource",
        status = "failed",
        expected = "$file:3-4",
        actual = "$file:2"
    )
    @test r.reason == "not selected: AtSource expected $file:3-4, found $file:2"
    r = row(calls & AtSource(other; first_line = 4), :g)
    @test !r.selected
    @test condition(r).expected == "$other:4" && condition(r).actual == "$file:4"
    r = row(at, :h)
    @test !r.selected
    @test condition(r).status == "failed" && condition(r).actual == "nothing:5"
    r = row(at, :u)
    @test !r.selected
    @test condition(r).status == "failed" && condition(r).actual == "nothing:nothing"

    # The other conditions and the selection are unchanged beside the source conditions.
    both = calls & Tagged(:none) & InSourceFile(file)
    r = row(both, :g)
    @test [c.check for c in r.explanation.checks] == ["Tagged", "InSourceFile"]
    @test !r.selected
end

@testset "HasKeyword shows the declaration of the keyword" begin
    code = quote
        f(x; timeout::Real = 1, opts...) = x
        g(x; timeout) = x
        h(x, timeout) = x
        k(x; time = 1) = x
        f(1; timeout = 2)
    end
    context = prepare_inspection_context(code)
    defs = PC(:execution_function)
    function row(pc, target_pc)
        target = only(select_joinpoints(context, target_pc).occurrences)
        result = explain_selection(context, pc; occurrence = target)
        @test plain_explain_value(result)
        r = only(result.occurrences)
        @test r.explained
        @test r.selected ==
              (r.id in Set(o.id for o in select_joinpoints(context, pc).occurrences))
        r
    end
    def(name) = PC(:execution_function; pattern = name)
    condition(r) = only(r.explanation.checks)
    f_record = "timeout; type = Real, hasdefault = true, variadic = false"
    g_record = "timeout; type = nothing, hasdefault = false, variadic = false"

    # The name alone: the actual is every field of the declaration of that name.
    r = row(defs & HasKeyword(:timeout), def(:f))
    @test r.selected && r.reason == "selected"
    @test condition(r) ==
          (check = "HasKeyword", status = "passed", expected = "timeout", actual = f_record)
    @test condition(row(defs & HasKeyword(:timeout), def(:g))) ==
          (check = "HasKeyword", status = "passed", expected = "timeout", actual = g_record)
    r = row(defs & HasKeyword(:opts; variadic = true), def(:f))
    @test r.selected
    @test condition(r).expected == "opts; variadic = true"
    @test condition(r).actual == "opts; type = nothing, hasdefault = false, variadic = true"

    # No keyword of that name: a positional parameter or a prefix of the name is not one.
    for name in (:h, :k)
        r = row(defs & HasKeyword(:timeout), def(name))
        @test !r.selected
        @test condition(r) == (
            check = "HasKeyword",
            status = "failed",
            expected = "timeout",
            actual = nothing
        )
        @test r.reason == "not selected: HasKeyword expected timeout, found nothing"
    end

    # The type, the default and the vararg mark: the declaration found is shown.
    r = row(defs & HasKeyword(:timeout; type = :Int), def(:f))
    @test !r.selected
    @test condition(r) == (
        check = "HasKeyword",
        status = "failed",
        expected = "timeout; type = Int",
        actual = f_record
    )
    @test r.reason ==
          "not selected: HasKeyword expected timeout; type = Int, found $f_record"
    r = row(defs & HasKeyword(:timeout; type = Real, hasdefault = true), def(:g))
    @test !r.selected
    @test condition(r).expected == "timeout; type = Real, hasdefault = true"
    @test condition(r).actual == g_record
    r = row(defs & HasKeyword(:timeout; hasdefault = false), def(:f))
    @test !r.selected && condition(r).actual == f_record
    r = row(defs & HasKeyword(:timeout; variadic = true), def(:f))
    @test !r.selected && condition(r).expected == "timeout; variadic = true"
    r = row(defs & HasKeyword(:timeout; type = :Real, hasdefault = true), def(:f))
    @test r.selected && condition(r).status == "passed"

    # A call passing the keyword is not a declaration of it.
    r = row(PC(:call_function) & HasKeyword(:timeout), PC(:call_function; pattern = :f))
    @test !r.selected
    @test condition(r).status == "failed" && condition(r).actual === nothing

    # The other conditions and the selection are unchanged beside HasKeyword.
    r = row(defs & Tagged(:none) & HasKeyword(:timeout), def(:f))
    @test [c.check for c in r.explanation.checks] == ["Tagged", "HasKeyword"]
    @test !r.selected
    @test r.explanation.checks[2].status == "passed"
end

@testset "HasWhereUpperBound shows the declared where bounds" begin
    code = quote
        number28(x::T) where {T <: Real} = x
        text28(x::T) where {T <: AbstractString} = x
        plain28(x::T) where {T} = x
        lower28(x::T) where {T >: Int} = x
        nested28(x::S) where {S <: Vector{T}} where {T <: Real} = x
        container28(x::(Vector{T} where {T <: Real})) = x
        pair28(x::T, y::U) where {T <: Integer, U <: Real} = x
        number28(1)
    end
    context = prepare_inspection_context(code)
    defs = PC(:execution_function)
    function row(pc, target_pc)
        target = only(select_joinpoints(context, target_pc).occurrences)
        result = explain_selection(context, pc; occurrence = target)
        @test plain_explain_value(result)
        r = only(result.occurrences)
        @test r.explained
        @test r.selected ==
              (r.id in Set(o.id for o in select_joinpoints(context, pc).occurrences))
        r
    end
    def(name) = PC(:execution_function; pattern = name)
    condition(r) = only(r.explanation.checks)

    # The expected bound, and every explicit upper bound of the method's where.
    r = row(defs & HasWhereUpperBound(:Real), def(:number28))
    @test r.selected && r.reason == "selected"
    @test condition(r) == (
        check = "HasWhereUpperBound",
        status = "passed",
        expected = "<: Real",
        actual = "T <: Real"
    )
    r = row(defs & HasWhereUpperBound(:Real), def(:text28))
    @test !r.selected
    @test condition(r) == (
        check = "HasWhereUpperBound",
        status = "failed",
        expected = "<: Real",
        actual = "T <: AbstractString"
    )
    @test r.reason ==
          "not selected: HasWhereUpperBound expected <: Real, found T <: AbstractString"
    # Source order, with the parameter when one is given.
    r = row(defs & HasWhereUpperBound(:Real; parameter = :S), def(:nested28))
    @test !r.selected
    @test condition(r).expected == "S <: Real"
    @test condition(r).actual == "S <: Vector{T}, T <: Real"
    r = row(defs & HasWhereUpperBound(:Real; parameter = :U), def(:pair28))
    @test r.selected && condition(r).actual == "T <: Integer, U <: Real"

    # No explicit upper bound on the method itself: found nothing.
    for name in (:plain28, :lower28, :container28)
        r = row(defs & HasWhereUpperBound(:Real), def(name))
        @test !r.selected
        @test condition(r) == (
            check = "HasWhereUpperBound",
            status = "failed",
            expected = "<: Real",
            actual = nothing
        )
    end
    r = row(PC(:call_function) & HasWhereUpperBound(:Real), PC(:call_function))
    @test !r.selected && condition(r).actual === nothing

    # The other conditions and the selection are unchanged beside it.
    r = row(defs & Tagged(:none) & HasWhereUpperBound(:Real), def(:number28))
    @test [c.check for c in r.explanation.checks] == ["Tagged", "HasWhereUpperBound"]
    @test !r.selected
    @test r.explanation.checks[2].status == "passed"
end


@testset "ReferenceKind shows the kind of the last operation of the read" begin
    code = quote
        ix47 = aa[1][2]
        fd47 = bb.f
        mx47 = cc[1].g
        ob47 = dd.f[1]
        zr47 = rr[]
        cl47 = f()[1]
    end
    context = prepare_inspection_context(code)
    refs = PC(:reference)
    function target(path)
        only(
            o for o in select_joinpoints(context, PC(:reference)).occurrences if
            endswith(o.path, path)
        )
    end
    function row(pc, occurrence)
        result = explain_selection(context, pc; occurrence)
        @test plain_explain_value(result)
        r = only(result.occurrences)
        @test r.explained
        @test r.selected ==
              (r.id in Set(o.id for o in select_joinpoints(context, pc).occurrences))
        r
    end
    condition(r) = only(r.explanation.checks)
    check(status, expected, actual) =
        (check = "ReferenceKind", status = status, expected = expected, actual = actual)

    # The kind of the outermost step, whatever the inner steps are.
    outer_index = target("ref[@name='aa'][@ref='%[][]']")
    r = row(refs & ReferenceKind(:index), outer_index)
    @test r.selected && r.reason == "selected"
    @test condition(r) == check("passed", "index", "index")
    r = row(refs & ReferenceKind(:field), outer_index)
    @test !r.selected
    @test condition(r) == check("failed", "field", "index")
    @test r.reason == "not selected: ReferenceKind expected field, found index"
    for (path, kind) in (
        "ref[@name='bb'][@ref='%.f']" => "field",
        "ref[@name='cc'][@ref='%[].g']" => "field",
        "ref[@name='cc'][@ref='%[]']" => "index",
        "ref[@name='dd'][@ref='%.f[]']" => "index",
        "ref[@name='dd'][@ref='%.f[]']/ref[@name='dd'][@ref='%.f']" => "field"
    )
        r = row(refs & ReferenceKind(:field), target(path))
        @test r.selected == (kind == "field")
        @test condition(r) == check(kind == "field" ? "passed" : "failed", "field", kind)
    end

    # A read without an index is an index read.
    zero =
        only(select_joinpoints(context, PC(:reference_array; index_count = 0)).occurrences)
    r = row(PC(:reference_array; index_count = 0) & ReferenceKind(:index), zero)
    @test r.selected
    @test condition(r) == check("passed", "index", "index")

    # An occurrence that is not a reference read has no kind.
    assignment =
        only(select_joinpoints(context, PC(:assignment; pattern = :fd47)).occurrences)
    r = row(PC(:assignment) & ReferenceKind(:field), assignment)
    @test !r.selected
    @test condition(r) == check("failed", "field", nothing)
    @test r.reason == "not selected: ReferenceKind expected field, found nothing"

    # The other conditions and the selection are unchanged beside it.
    r = row(refs & Tagged(:none) & ReferenceKind(:index), outer_index)
    @test [c.check for c in r.explanation.checks] == ["Tagged", "ReferenceKind"]
    @test !r.selected
    @test r.explanation.checks[2].status == "passed"
end

@testset "Default argument checks follow the selector" begin
    code = quote
        function build54(x = 1, ::Int = 2; weight = x)
            x + weight
        end
        Base.show54(io, y::Int = 3)::Nothing = nothing
        other54(z) = g(z)
    end
    context = prepare_inspection_context(code)
    defaults = select_joinpoints(context, PC(:default_argument)).occurrences
    @test length(defaults) == 4
    target(owner, name) = only(
        o for
        o in defaults if occursin("[@owner='$owner']", o.path) && occursin(name, o.path)
    )
    weight = target("build54", "[@name='weight']")
    x = target("build54", "[@name='x']")
    nameless = target("build54", "[@position='2']")
    y = target("Base.show54", "[@name='y']")
    call = only(select_joinpoints(context, PC(:call_function; pattern = :g)).occurrences)
    function row(pc, occurrence)
        result = explain_selection(context, pc; occurrence)
        @test plain_explain_value(result)
        r = only(result.occurrences)
        @test r.explained
        @test r.selected ==
              (r.id in Set(o.id for o in select_joinpoints(context, pc).occurrences))
        r
    end
    check(name, status, expected, actual) =
        (check = name, status = status, expected = expected, actual = actual)
    kind(status, actual) = check("kind", status, "DefaultArgumentNode", actual)

    # Without conditions only the kind is checked.
    r = row(PC(:default_argument), weight)
    @test r.selected && r.reason == "selected"
    @test r.explanation.form == "leaf"
    @test r.explanation.checks == [kind("passed", "DefaultArgumentNode")]
    r = row(PC(:default_argument), call)
    @test !r.selected
    @test r.explanation.checks == [kind("failed", "FunctionCallNode")]
    @test r.reason ==
          "not selected: kind expected DefaultArgumentNode, found FunctionCallNode"

    # Each given field is a check, in the order of the pointcut's fields.
    full = PC(
        :default_argument;
        owner = :build54,
        parameter = :weight,
        keyword = true,
        position = 1
    )
    r = row(full, weight)
    @test r.selected
    @test r.explanation.checks == [
        kind("passed", "DefaultArgumentNode"),
        check("owner", "passed", "== build54", "build54"),
        check("parameter", "passed", "== weight", "weight"),
        check("keyword", "passed", true, true),
        check("position", "passed", 1, 1)
    ]
    r = row(full, x)
    @test !r.selected
    @test [c.status for c in r.explanation.checks] == ["passed", "passed", "failed", "failed", "passed"]
    @test r.explanation.checks[3] == check("parameter", "failed", "== weight", "x")
    @test r.explanation.checks[4] == check("keyword", "failed", true, false)
    @test r.reason == "not selected: parameter expected == weight, found x"

    # A qualified owner is its written name; a substring matches it.
    r = row(PC(:default_argument; owner = "show"), y)
    @test r.selected
    @test r.explanation.checks[2] ==
          check("owner", "passed", "contains \"show\"", "Base.show54")
    r = row(PC(:default_argument; owner = :show54), y)
    @test !r.selected
    @test r.explanation.checks[2] == check("owner", "failed", "== show54", "Base.show54")

    # An argument without a name has none: only the empty substring matches it.
    r = row(PC(:default_argument; parameter = :x), nameless)
    @test !r.selected
    @test r.explanation.checks[2] == check("parameter", "failed", "== x", nothing)
    r = row(PC(:default_argument; parameter = ""), nameless)
    @test r.selected
    @test r.explanation.checks[2] == check("parameter", "passed", "contains \"\"", nothing)
    r = row(PC(:default_argument; parameter = "x"), nameless)
    @test !r.selected
    r = row(PC(:default_argument; position = 1, keyword = false), nameless)
    @test !r.selected
    @test r.explanation.checks[2:3] ==
          [check("keyword", "passed", false, false), check("position", "failed", 1, 2)]
    @test r.reason == "not selected: position expected 1, found 2"

    # Conditions and combinations explain each part as the selector decides it.
    r = row(PC(:default_argument) & Within(PC(:execution_function; pattern = :build54)), y)
    @test !r.selected && r.explanation.form == "filtered"
    r = row(Except(PC(:default_argument), PC(:default_argument; keyword = true)), weight)
    @test !r.selected && r.explanation.branch == "both"
    for pc in (
        full,
        PC(:default_argument; owner = "54", keyword = false),
        PC(:default_argument) | PC(:call_function),
        PC(:default_argument) & Tagged(:hot)
    )
        result = explain_selection(context, pc)
        selected = Set(o.id for o in select_joinpoints(context, pc).occurrences)
        @test all(o -> o.explained && o.selected == (o.id in selected), result.occurrences)
    end
end

@testset "Individual explanations reuse only retained static memberships" begin
    source = :(
        begin
            f(1)
            f(2)
            g(3)
        end
    )
    pc = PC(:call_function; pattern = :f)
    for capacity in (0, 1, nothing)
        context = prepare_inspection_context(source; query_cache_capacity = capacity)
        targets = select_joinpoints(context, pc).occurrences
        queries = getfield(context, :_queries)
        expected = explain_selection(context, pc)
        for target in targets
            result = explain_selection(context, pc; occurrence = target)
            @test only(result.occurrences) ==
                  only(filter(o -> o.id == target.id, expected.occurrences))
            @test result == explain_selection(context, pc; occurrence = target.id)
        end
        first_sets = copy(queries.memberships)
        @test isempty(first_sets) == (capacity == 0)
        explain_selection(context, pc; occurrence = first(targets).id)
        @test all(queries.memberships[key] === ids for (key, ids) in first_sets)
        for condition in (:enabled, :different)
            guarded = pc & RuntimeIf(condition)
            row = only(
                explain_selection(context, guarded; occurrence = first(targets)).occurrences
            )
            @test only(row.explanation.checks).expected == string(RuntimeIf(condition))
            @test row.runtime_guarded && row.selected
        end
        explain_selection(context, PC(:call_function; pattern = :g))
        @test all(haskey(queries.results, key) for key in keys(queries.memberships))
        capacity == 1 && @test length(queries.memberships) == 1
        capacity == 0 && @test isnothing(queries.nodes_by_id)
        for bad in (true, 0, -1, expected.occurrence_count + 1, big(typemax(Int)) + 1)
            @test_throws ArgumentError explain_selection(context, pc; occurrence = bad)
        end
        prior = explain_selection(context, pc; occurrence = first(targets))
        clear_selection_cache!(context)
        @test isempty(queries.memberships)
        @test isnothing(queries.nodes_by_id)
        @test prior == explain_selection(context, pc; occurrence = first(targets))
    end
    context = prepare_inspection_context(source)
    for query in (
        pc | PC(:call_function; pattern = :g),
        pc & Within(PC(:call_function)),
        Except(PC(:call_function), pc),
        PC(:xpath; xpath = "//call")
    )
        all_rows = explain_selection(context, query).occurrences
        for row in all_rows
            @test only(
                explain_selection(context, query; occurrence = row.id).occurrences
            ) == row
        end
    end
end

@testset "Optional occurrences keep their identity across pointcuts" begin
    zero_pc = PC(:reference_array; index_count = 0)
    context = prepare_inspection_context(:(r[]))
    target = only(select_joinpoints(context, zero_pc).occurrences)
    for occurrence in (target, target.id)
        result = explain_selection(context, PC(:reference_array); occurrence)
        @test plain_explain_value(result)
        @test result.selected_count == 0 && result.occurrence_count == 0
        row = only(result.occurrences)
        @test Tuple(row.location.position) == target.location.position
        @test !row.selected && !row.explained && !row.runtime_guarded
        @test startswith(row.reason, "not selected; ")
    end
    @test only(explain_selection(context, zero_pc; occurrence = target).occurrences).selected

    # Each optional sort numbers its occurrences after the normal ones, so these collide.
    mixed = prepare_inspection_context(quote
        g(1)
        r[]
        true && false
        h(x = 1) = x
    end)
    only_hit(pc) = only(select_joinpoints(mixed, pc).occurrences)
    zero = only_hit(zero_pc)
    operation = only_hit(PC(:short_circuit))
    default = only_hit(PC(:default_argument))
    call = only_hit(PC(:call_function; pattern = :g))
    @test zero.id == operation.id == default.id
    stats = selection_cache_stats(mixed)
    first_result = explain_selection(mixed, zero_pc; occurrence = operation)
    all_key = (true, true, true)
    full_index = getfield(mixed, :_opt_in_indexes)[all_key]
    @test explain_selection(mixed, zero_pc; occurrence = operation) == first_result
    @test getfield(mixed, :_opt_in_indexes)[all_key] === full_index
    @test selection_cache_stats(mixed) == stats
    for (pc, id) in (
        (PC(:short_circuit), zero.id),
        (zero_pc, operation.id),
        (PC(:call_function), default.id)
    )
        @test_throws ArgumentError explain_selection(mixed, pc; occurrence = id)
    end
    @test_throws ArgumentError explain_selection(mixed, zero_pc; occurrence = 1000)
    @test only(
        explain_selection(mixed, PC(:short_circuit); occurrence = call.id).occurrences
    ).location.position == collect(call.location.position)

    for (pc, target) in (
        (PC(:short_circuit), zero),
        (zero_pc, operation),
        (PC(:call_function), default),
        (PC(:default_argument), operation)
    )
        row = only(explain_selection(mixed, pc; occurrence = target).occurrences)
        @test row.location.position == collect(target.location.position)
        @test row.kind == string(target.kind)
        @test !row.selected
    end

    # An index that holds both sorts numbers them differently from either alone.
    both = PC(:short_circuit) | zero_pc
    selected = select_joinpoints(mixed, both).occurrences
    @test length(selected) == 2
    for target in (zero, operation)
        row = only(explain_selection(mixed, both; occurrence = target).occurrences)
        @test row.selected && row.explained
        @test row.location.position == collect(target.location.position)
        @test row.id in Set(o.id for o in selected)
    end

    # Operands become children of the operation, so a parent-child XPath differs there.
    nested = prepare_inspection_context(quote
        function outer()
            true && g(1)
        end
    end)
    xpath = PC(:xpath; xpath = "//function/call")
    plain = select_joinpoints(nested, xpath).occurrences
    inner = only(select_joinpoints(nested, PC(:short_circuit)).occurrences)
    moved = only(
        filter(
            o -> o.kind == :call,
            select_joinpoints(
                nested,
                PC(:short_circuit) | PC(:call_function; pattern = :g)
            ).occurrences
        )
    )
    row = only(explain_selection(nested, xpath; occurrence = moved).occurrences)
    @test row.selected && row.id == only(plain).id
    row = only(explain_selection(nested, xpath; occurrence = inner).occurrences)
    @test !row.selected
    @test [o.path for o in select_joinpoints(nested, xpath).occurrences] == [o.path for o in plain]
end

end

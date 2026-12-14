# Introduction cost of Advice-only streaming loads and of structs with many
# introductions. Dependency-free:
#   julia --startup-file=no --project=. benchmark/introduction_cost.jl output.csv
# Each row is `case,sample,seconds,bytes,code`; compare minimum time and bytes
# between processes that load different package sources. `code` is the length of
# the printed statements that a case returns (empty for other results), the size
# of the generated code.
using AspectWeaver

const AJ = AspectWeaver
const WEAVING = normpath(joinpath(@__DIR__, "..", "src", "weaving"))

# The package's own weaving sources, with includes inlined and the precompile
# workload left out, give a large valid file of ordinary declarations.
function inline_includes(path)
    out = IOBuffer()
    for line in eachline(path)
        m = match(r"^include\(\"(.+)\"\)$", line)
        if isnothing(m)
            println(out, line)
        elseif m[1] != "precompile.jl"
            print(out, inline_includes(joinpath(dirname(path), m[1])))
        end
    end
    String(take!(out))
end

function weaving_body()
    text = inline_includes(joinpath(WEAVING, "Weaving.jl"))
    # Drop the `module Weaving` wrapper; callers choose the enclosing scope.
    lines = split(text, '\n')
    first = findfirst(l -> startswith(l, "module Weaving"), lines)
    last = findlast(==("end"), lines)
    join(lines[(first+1):(last-1)], '\n')
end

const ADVICE = [
    Aspect(
        @PointcutCallFunction(:never_called_by_weaving),
        @AdviceBefore(jp -> :(nothing))
    )
]

function load_case(source, scope_name)
    dir = mktempdir()
    path = joinpath(dir, "large.jl")
    write(path, "@useasp\n" * source)
    function run()
        scope = Module(scope_name)
        Core.eval(scope, :(using AspectWeaver))
        setupasp(ADVICE; scope)
        include_weaved(scope, path)
    end
end

const STRUCT_COUNT = 150

function struct_source()
    io = IOBuffer()
    println(io, "abstract type IntroducedRoot end")
    for i = 1:STRUCT_COUNT
        if i % 3 == 0
            println(
                io,
                "struct S$i\n    a::Int\n    b\n    S$i(a) = new(a, a)\n    S$i(a, b) = new(a, b)\nend"
            )
        elseif i % 3 == 1
            println(io, "struct S$i\n    a::Int\n    b::Float64\n    c\nend")
        else
            println(
                io,
                "Base.@kwdef struct S$i\n    a::Int = 1\n    b::String = \"x\"\nend"
            )
        end
        println(io, "read_a(x::S$i) = x.a")
    end
    String(take!(io))
end

const STRUCT_INTRODUCTIONS = [
    Introduction(@PointcutStruct("S"), t -> :(describe(x::$(t.name)) = $(string(t.name)))),
    Introduction(@PointcutStruct("S"), t -> IntroducedField(:(extra::Int = 7))),
    Introduction(
        @PointcutStruct("S"),
        t ->
            [IntroducedSupertype(:IntroducedRoot), :(twice(x::$(t.name), y::Int) = 2y)]
    ),
    Introduction(@PointcutStruct("S"), t -> :(tag(::Type{$(t.name)}) = :tagged))
]

# One struct receiving `n` methods of one generic that differ only in a literal
# type parameter, so none collide but all share one collision group.
const METHOD_TARGET = Meta.parseall("struct MethodTarget
    a::Int
end")

method_introduction(n) = Introduction(
    @PointcutStruct(:MethodTarget),
    t -> [:(introduced(x::$(t.name), ::Val{$i}) = $i) for i = 1:n]
)

function method_case(n)
    top = AJ.Weaving.top_statements(
        AJ.Weaving.pre_weave(pwd(), true; copy = true)(METHOD_TARGET)
    )
    introductions = [method_introduction(n)]
    () -> AJ.Weaving.introduce(top, introductions)
end

# `count` structs whose only introduction is one method each.
function method_only_case(count)
    io = IOBuffer()
    for i = 1:count
        println(
            io,
            "struct M$i
    a::Int
    b
end"
        )
    end
    top = AJ.Weaving.top_statements(
        AJ.Weaving.pre_weave(pwd(), true; copy = true)(Meta.parseall(String(take!(io))))
    )
    introductions = [Introduction(@PointcutStruct("M"), t -> :(describe(x::$(t.name)) = 1))]
    () -> AJ.Weaving.introduce(top, introductions)
end

# Where-binder signatures: keys of `count` copies of one method definition.
where_chain(b) = Any[:T1; [Expr(:(<:), Symbol(:T, i), Symbol(:T, i - 1)) for i = 2:b]]

function where_definition(binders, args)
    Expr(:(=), Expr(:where, Expr(:call, :f, args...), binders...), :nothing)
end

const WHERE_SIGNATURES = [
    "signature_few" =>
        (:(f(x::T, y::Vector{S}, z = 1) where {T <: Real, S <: T} = nothing), 2000),
    "signature_chain_200" => (where_definition(where_chain(200), Any[:(x::T200)]), 20),
    "signature_chain_200_defaults_8" => (
        where_definition(
            where_chain(200),
            Any[:(x::T200); [Expr(:kw, Expr(:(::), :y, Symbol(:T, 25k)), 1) for k = 1:8]]
        ),
        20
    ),
    "signature_lower_bounds_100" => (
        where_definition(
            Any[:T1; [Expr(:(>:), Symbol(:T, i), Symbol(:T, i - 1)) for i = 2:100]],
            Any[:(x::T100)]
        ),
        50
    ),
    # A bound naming a later binder refers to an outer name, so this keeps one.
    "signature_cycle_100" => (
        where_definition(
            Any[[Expr(:(<:), Symbol(:T, i), Symbol(:T, i%100+1)) for i = 1:100]...],
            Any[:(x::T1)]
        ),
        50
    )
]

signature_case((ex, count)) = () -> for _ = 1:count
    AJ.Weaving.introduction_signature(ex)
end

# `count` structs with `b` chained parameters `P1, P2 <: P1, ...` (none for
# `b == 0`) receiving one field, so their constructors are rewritten. `bound`
# gives the upper bound of a parameter from the previous one.
function field_struct_case(b, count; bound = identity)
    params = Any[:P1; [Expr(:(<:), Symbol(:P, i), bound(Symbol(:P, i - 1))) for i = 2:b]]
    head(i) = b == 0 ? Symbol(:F, i) : Expr(:curly, Symbol(:F, i), params...)
    field = Expr(:(::), :a, b == 0 ? :Int : Symbol(:P, b))
    structs = Expr(
        :toplevel,
        [Expr(:struct, false, head(i), Expr(:block, field)) for i = 1:count]...
    )
    top = AJ.Weaving.top_statements(AJ.Weaving.pre_weave(pwd(), true; copy = true)(structs))
    introductions =
        [Introduction(@PointcutStruct("F"), t -> IntroducedField(:(extra::Int = 7)))]
    () -> AJ.Weaving.introduce(top, introductions)
end

# Evaluating the woven code of one struct with `b` chained parameters and one
# introduced field, in a fresh module each time. Before G127 Julia took minutes
# for more than about 40 parameters, so these cases need the G127 sources.
function field_chain_eval_case(b)
    params = Any[:P1; [Expr(:(<:), Symbol(:P, i), Symbol(:P, i - 1)) for i = 2:b]]
    source = Expr(
        :struct,
        false,
        Expr(:curly, :Chain, params...),
        Expr(:block, Expr(:(::), :a, Symbol(:P, b)))
    )
    introductions =
        [Introduction(@PointcutStruct(:Chain), t -> IntroducedField(:(tag = 0)))]
    woven = weave(Expr(:toplevel, source), Aspect[]; introductions)
    () -> Core.eval(Module(:FieldChain), woven)
end

function cases()
    body = weaving_body()
    big = Meta.parseall("module BigWeaving\n" * body * "\nend\n").args
    top = AJ.Weaving.top_statements(
        AJ.Weaving.pre_weave(pwd(), true; copy = true)(Expr(:toplevel, big...))
    )
    structs = Meta.parseall(struct_source())
    structs_top =
        AJ.Weaving.top_statements(AJ.Weaving.pre_weave(pwd(), true; copy = true)(structs))
    weave_structs() =
        weave(deepcopy(structs), Aspect[]; introductions = STRUCT_INTRODUCTIONS)
    [
        # Advice only: one large module statement and many top-level statements.
        "load_module" => load_case("module BigWeaving\n" * body * "\nend\n", :LoadModule),
        "load_flat" => load_case(body, :LoadFlat),
        "introduce_empty_module" =>
            () -> AJ.Weaving.introduce(
                top,
                Introduction[];
                collision_context = AJ.Weaving.IntroductionCollisionContext()
            ),
        "introduce_structs" =>
            () -> AJ.Weaving.introduce(structs_top, STRUCT_INTRODUCTIONS),
        "weave_structs" => weave_structs,
        "introduce_methods_10" => method_case(10),
        "introduce_methods_100" => method_case(100),
        "introduce_methods_1000" => method_case(1000),
        "introduce_method_only_structs_100" => method_only_case(100),
        "introduce_method_only_structs_1000" => method_only_case(1000),
        [name => signature_case(case) for (name, case) in WHERE_SIGNATURES]...,
        "introduce_field_structs_100" => field_struct_case(0, 100),
        "introduce_field_chain_1_x100" => field_struct_case(1, 100),
        "introduce_field_chain_5_x100" => field_struct_case(5, 100),
        "introduce_field_chain_50_x10" => field_struct_case(50, 10),
        "introduce_field_chain_200" => field_struct_case(200, 1),
        # Bounds that are not parameter names are read from the struct.
        "introduce_field_vector_chain_50_x10" =>
            field_struct_case(50, 10; bound = p -> :(AbstractVector{$p})),
        "eval_field_chain_50" => field_chain_eval_case(50),
        "eval_field_chain_200" => field_chain_eval_case(200)
    ]
end

function run_benchmark(path; samples = 7, warmup = 2)
    open(path, "w") do io
        println(io, "case,sample,seconds,bytes,code")
        for (name, f) in cases()
            for _ = 1:warmup
                f()
            end
            GC.gc()
            for sample = 1:samples
                t = @timed f()
                code = t.value isa AbstractVector ? length(string(t.value)) : ""
                println(io, join((name, sample, t.time, t.bytes, code), ','))
            end
        end
    end
end

isempty(ARGS) || run_benchmark(ARGS[1])

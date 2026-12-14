# Compare stored data independently of the codec's own canonicalization.
function codec_snapshot(x)
    x isa Expr && return (:expr, x.head, map(codec_snapshot, x.args))
    x isa QuoteNode && return (:quote, codec_snapshot(x.value))
    x isa LineNumberNode && return (:line, x.line, x.file)
    x isa AbstractVector && return (typeof(x), map(codec_snapshot, x))
    x isa Tuple && return map(codec_snapshot, x)
    if x isa Union{Pointcut, PointcutCondition, ArgumentSpec}
        # Control-flow conditions own fresh runtime state; equality ignores it.
        names = filter(!=(:id), collect(fieldnames(typeof(x))))
        return (
            nameof(typeof(x)),
            tuple((codec_snapshot(getfield(x, f)) for f in names)...)
        )
    end
    (typeof(x), x)
end
struct CodecUnknownPointcut <: Pointcut end
struct CodecUnknownCondition <: PointcutCondition end
struct CodecLabeledPointcut <: Pointcut end
Base.show(io::IO, ::CodecLabeledPointcut) = print(io, "labeled")
const CodecSideEffectSentinel = Ref(0)
codec_side_effect() = (CodecSideEffectSentinel[] += 1; :called)

# The text is Julia: evaluating it in a module that uses AspectWeaver builds the value.
const CodecEvalModule = Module(:CodecEvalModule)
Core.eval(CodecEvalModule, :(using AspectWeaver))

@testset "Pointcut data codec" begin
    AJ = AspectWeaver
    roundtrip(pc) = begin
        text = repr(pc)
        restored = parse_pointcut(text)
        @test repr(restored) == text
        @test isequal(codec_snapshot(restored), codec_snapshot(pc))
        evaluated = Core.eval(CodecEvalModule, Meta.parse(text))
        @test repr(evaluated) == text
        @test isequal(codec_snapshot(evaluated), codec_snapshot(pc))
        @test sprint(show, pc) == text
        restored
    end
    kinds = (
        :assignment,
        :assignment_array,
        :assignment_struct,
        :call_function,
        :execution_function,
        :execution_do_block,
        :execution_arrow,
        :execution_anonymous_function,
        :module,
        :struct,
        :reference,
        :reference_array,
        :reference_struct,
        :update_assignment,
        :for,
        :generator
    )
    for kind in kinds
        roundtrip(PC(kind; file = "入力\\\"file\n.jl", line = 37))
    end
    @test repr(PC(:call_function; pattern = :foo)) ==
          "PC(:call_function; pattern=:foo, argc=nothing, file=\"\", line=0)"
    for pattern in (
        nothing,
        :foo,
        "foo",
        Symbol("雪 🐱 \" \\ \n \$"),
        Symbol(""),
        Symbol("+"),
        :end,
        Symbol("true"),
        :雪
    )
        roundtrip(
            PC(
                :call_function;
                pattern = pattern,
                argc = 2,
                file = "雪.jl",
                line = typemax(Int)
            )
        )
    end
    @test repr(PC(:call_function; pattern = Symbol("true"))) ==
          "PC(:call_function; pattern=Symbol(\"true\"), argc=nothing, file=\"\", line=0)"
    @test codec_snapshot(parse_pointcut("PC(:call_function; pattern=:foo)")) !=
          codec_snapshot(parse_pointcut("PC(:call_function; pattern=\"foo\")"))
    roundtrip(PC(:module; pattern = :Outer, notbare = false))
    roundtrip(PC(:struct; pattern = "Record", mutable = true))
    roundtrip(PC(:update_assignment; pattern = :x, op = Symbol("⊻")))
    roundtrip(PC(:for; iterc = 2))
    roundtrip(PC(:generator; iterc = 1))
    xpath = roundtrip(AJ.Weaving.PointcutXPath(".//call[@name=\"雪\"]", "xpath.jl", 49))
    @test xpath isa AJ.Weaving.PointcutXPath
    @test repr(xpath) ==
          "PC(:xpath; xpath=\".//call[@name=\\\"雪\\\"]\", file=\"xpath.jl\", line=49)"
    # A FilteredPointcut without conditions is written as its base.
    @test repr(AJ.FilteredPointcut(PC(:assignment), ())) == repr(PC(:assignment))

    a = PC(:call_function; pattern = :a, file = "a.jl", line = 4)
    b = PC(:assignment; pattern = :b)
    c = PC(:xpath; xpath = "//function", file = "c.jl", line = 8)
    for pc in (
        a | b,
        a & b,
        (a | b) & c,
        a | (b & c),
        (a | b) | c,
        a | (b | c),
        (a & b) & c,
        a & (b & c),
        a | a
    )
        roundtrip(pc)
    end
    @test codec_snapshot(
        parse_pointcut(
            "PC(:call_function) | PC(:assignment) & PC(:xpath; xpath=\"//function\")"
        )
    ) == codec_snapshot(
        PC(:call_function) |
        (PC(:assignment) & AJ.Weaving.PointcutXPath("//function", "", 0))
    )
    @test repr((a | b) | c) != repr(a | (b | c))
    roundtrip(a & NamePrefix("雪\"\\\n\$"))
    roundtrip(
        a & Tagged(Symbol("追跡")) & Within(
            (PC(:module) | PC(:module; pattern = :Inner)) & ModulePath((:Outer, :Inner))
        )
    )
    roundtrip(PC(:module) & ModulePath((:Outer, Symbol("内側"), Symbol("a b"))))
    roundtrip(a & WithinModule((:Outer, :Inner)))
    # PCRE `$` also matches before a final newline; such names are not identifiers.
    for name in ("foo\n", "foo!\n")
        symbol = Symbol(name)
        pc = PC(:call_function; pattern = symbol)
        @test parse_pointcut(repr(pc)) == pc
        @test occursin("Symbol(" * repr(name) * ")", repr(pc))
        roundtrip(pc)
        roundtrip(PC(:module) & ModulePath((:Outer, symbol)))
    end
    # Ordinary names are written unchanged.
    @test repr(PC(:call_function; pattern = :foo!)) ==
          "PC(:call_function; pattern=:foo!, argc=nothing, file=\"\", line=0)"
    @test repr(ModulePath((:Outer, :_x1))) == "ModulePath((:Outer, :_x1))"
    roundtrip(a & Broadcasting() & Broadcasting(false))
    roundtrip(PC(:call_function; pattern = NamePrefix("get_")))
    @test length(parse_pointcut(repr(a & Tagged(:one) & Tagged(:two))).conditions) == 2

    # The macro's captured metadata survives, while factory defaults remain empty.
    macro_pc = @PCCallFunc :foo
    roundtrip(macro_pc)
    @test macro_pc.line > 0
    @test parse_pointcut(repr(macro_pc)).file == macro_pc.file
    @test PC(:call_function; pattern = :foo).line == 0

    @testset "all argument fields and inert data" begin
        type_ast = Expr(:where, Expr(:curly, :Vector, Expr(:<:, :T, :Real)), :T)
        expression = Expr(
            :call,
            :dangerous_name,
            QuoteNode(:sym),
            Expr(:., :Base, QuoteNode(:Int)),
            Expr(:call, :run, Expr(:vect, 1.5, 'c', "s"))
        )
        args = [
            ArgumentSpec(:normal, :x, type_ast, true, true, expression),
            ArgumentSpec(
                :kw,
                :option,
                QuoteNode(:T),
                false,
                true,
                (
                    nothing,
                    true,
                    '雪',
                    "\"\\\n\$",
                    Symbol("with space"),
                    Int8(-8),
                    UInt8(255),
                    UInt64(typemax(UInt64)),
                    UInt128(typemax(UInt128)),
                    Int128(typemax(Int)) + 1,
                    typemin(Int128),
                    Float16(1.5),
                    Float32(-0.0),
                    Float32(NaN),
                    -0.0,
                    1.0e300,
                    5.0e-324,
                    Inf,
                    -Inf,
                    NaN,
                    typemin(Int),
                    typemax(Int),
                    Any[:x, 2],
                    Any[],
                    Symbol[:x, :y],
                    Int[],
                    Float32[1.5, -Inf, NaN],
                    UInt128[typemax(UInt128)],
                    Expr[:(a + b)],
                    LineNumberNode[],
                    (1,),
                    ()
                )
            )
        ]
        for kind in (
            :execution_function,
            :execution_do_block,
            :execution_arrow,
            :execution_anonymous_function
        )
            roundtrip(PC(kind; args = args))
            noargs = roundtrip(PC(kind; args = nothing))
            emptyargs = roundtrip(PC(kind; args = ArgumentSpec[]))
            @test noargs.args === nothing
            @test emptyargs.args == ArgumentSpec[]
            @test repr(noargs) != repr(emptyargs)
        end
        for helper in (
            AAny,
            VAAny,
            () -> KAAny(:k),
            () -> KVAAny(:k),
            () -> AType(:Int),
            () -> VAType(type_ast),
            () -> KAType(:Int, :k),
            () -> KVAType(:(Dict{Symbol, Vector{Int}}), :k; hasdefault = true)
        )
            roundtrip(PC(:execution_function; args = [helper()]))
        end
        written = repr(PC(:execution_function; args = [AType(:(Vector{Int}), :x)]))
        @test occursin(
            "args=ArgumentSpec[ArgumentSpec(:normal, :x, :(Vector{Int}), false, false, nothing)]",
            written
        )
        # Quoted syntax is data: the call inside is never run.
        literal = parse_pointcut(
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, :(codec_side_effect()), false, false, :(:x))])"
        )
        @test literal.args[1].type == :(codec_side_effect())
        @test literal.args[1].expression == QuoteNode(:x)
        @test CodecSideEffectSentinel[] == 0
        roundtrip(literal)
        # Plain vectors take the element type that Julia gives them.
        @test parse_pointcut("PC(:execution_function; args=[])").args == ArgumentSpec[]
    end

    # `_dsl_write` is the strict writer that `parse_pointcut` checks its result with.
    @testset "values without a faithful Julia spelling are rejected" begin
        spec(type = nothing, expression = nothing) = PC(
            :execution_function;
            args = [ArgumentSpec(:normal, nothing, type, false, false, expression)]
        )
        # Either the strict writer rejects the value or its text is not read back.
        strict_roundtrip(pc) = parse_pointcut(AJ.Weaving._dsl_write(pc))
        for payload in (
            Int,
            identity,
            Dict(:x => 1),
            Set([1]),
            BigInt(1),
            LineNumberNode(1, :x),
            Union{Int, Nothing}[1],
            Expr(:call, :f, LineNumberNode(3, Symbol("x.jl"))),
            Expr(:call, :f, Int8(1)),
            Expr(:call, :f, Expr(:$, :x)),
            Expr(:quote, Expr(:call, :f)),
            Expr(:macrocall, Symbol("@m"), nothing),
            Expr(:string, "inert ", :payload)
        )
            @test_throws ArgumentError strict_roundtrip(spec(payload))
            @test_throws ArgumentError strict_roundtrip(spec(nothing, payload))
            # Display does not reject them.
            @test repr(spec(payload)) isa String
        end
        err = try
            AJ.Weaving._dsl_write(spec(Expr(:call, :f, Int8(1))))
        catch caught
            caught
        end
        @test occursin("does not read back", sprint(showerror, err))
        # Quoted literals keep their exact types and values.
        for literal in (1, 1.5f0, -0.0, 0x01, true, 'a', "s", :s, QuoteNode(:s))
            text = AJ.Weaving._dsl_write(spec(nothing, Expr(:call, :f, literal)))
            restored = only(parse_pointcut(text).args[1].expression.args[2:end])
            @test restored isa typeof(literal) && isequal(restored, literal)
        end
        wide = Meta.parse("170141183460469231731687303715884105728")
        @test parse_pointcut(AJ.Weaving._dsl_write(spec(wide))).args[1].type == wide
        for literal in (Float16(1), Int128(2)^100, big(1), nothing, Int128, [1])
            @test_throws ArgumentError AJ.Weaving._dsl_write(
                spec(nothing, Expr(:call, :f, literal))
            )
        end
        # A mismatch deep in a large expression is still found.
        deep = foldl((ex, _) -> Expr(:call, :f, ex), 1:100; init = Int8(1))
        @test_throws ArgumentError AJ.Weaving._dsl_write(spec(deep))
        wide_args = Expr(:call, :f, ntuple(identity, 5000)..., Int8(1))
        @test_throws ArgumentError AJ.Weaving._dsl_write(spec(wide_args))
        @test AJ.Weaving._dsl_write(spec(Expr(:call, :f, ntuple(identity, 5000)...))) isa
              String
    end

    @testset "rejections never execute code" begin
        sentinel = CodecSideEffectSentinel
        target = string(@__MODULE__) * ".CodecSideEffectSentinel[] = 1"
        bad = [
            "",
            " ",
            "# only a comment",
            "PC(\"call_function\")",
            "PC(:unknown)",
            "PC(:call_function); PC(:assignment)",
            "PC(:call_function) PC(:assignment)",
            "PC(:call_function)\nPC(:assignment)",
            "AspectWeaver.PC(:call_function)",
            "Base.exit()",
            "run(\"bad\")",
            "PC(:call_function; pattern=run(`calc`))",
            "PC(:call_function; pattern=codec_side_effect())",
            "PC(:call_function, pattern=codec_side_effect())",
            "PC(:call_function; pattern=Symbol(codec_side_effect()))",
            "PC(:call_function; pattern=:x) | codec_side_effect()",
            "f(x)",
            "eval(:(codec_side_effect()))",
            "Core.eval(Main, :(codec_side_effect()))",
            "include(\"x.jl\")",
            "@PCCallFunc :foo",
            "@eval codec_side_effect()",
            "PC(:call_function; pattern=\"\$(codec_side_effect())\")",
            "PC(:call_function; pattern=\"\$(" * target * ")\")",
            "PC(:call_function; pattern=(" * target * "))",
            "PC(:call_function; pattern=(sentinel[]=1))",
            "PC(:call_function; pattern=\$(codec_side_effect()))",
            "PC(:assignment; type=:(Vector{\$(codec_side_effect())}))",
            "PC(:assignment; type=:(:(\$(codec_side_effect()))))",
            "begin sentinel[]=1; PC(:call_function) end",
            "let x = codec_side_effect(); PC(:call_function) end",
            "(() -> PC(:call_function))()",
            "PC(:call_function)()",
            "PC(:call_function).line",
            "[PC(:call_function)][1]",
            "x = PC(:call_function)",
            "PC(:call_function; argc=Int8(1) + 1)",
            "PC(:call_function; pattern=:x, pattern=:y)",
            "PC(:call_function; pattern)",
            "PC(:call_function; kw...)",
            "PC(:call_function; argc=true)",
            "PC(:call_function; argc=-1)",
            "PC(:for; iterc=0)",
            "PC(:call_function; line=-1)",
            "PC(:call_function; line=true)",
            "PC(:call_function; file=:file)",
            "PC(:xpath)",
            "PC(:xpath; xpath=:call)",
            "PC(:xpath; xpath=\"//call\", line=-1)",
            "PC(:xpath; xpath=\"//call\", extra=1)",
            "Tagged(:x)",
            "PC(:call_function) | Tagged(:x)",
            "Tagged(:x) & PC(:call_function)",
            "PC(:call_function) & ModulePath((:M,))",
            "PC(:call_function; args=[])",
            "PC(:execution_function; args=[ArgumentSpec(:other, nothing, nothing, false, false, nothing)])",
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, Base.Int, false, false, nothing)])",
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, Int, false, false, nothing)])",
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, Float32(\"bad\"), false, false, nothing)])",
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, Int8(300), false, false, nothing)])",
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, nothing, false, false, Int8[300])])",
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, nothing, false, false, Dict[])])",
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, nothing, false, false, :(begin x end))])",
            "PC(:call_function; pattern=Symbol(1))",
            "PC(:call_function; pattern=Symbol(\"a\", \"b\"))",
            "PC(:call_function; pattern=\"unterminated)",
            "PC(:call_function; pattern=\"\\q\")",
            "PC(:call_function; pattern='ab')",
            "PC(:call_function; pattern=:x...)",
            "PC(:call_function; pattern=r\"x\")",
            # The pre-scan rejects what the format never needs outside strings.
            "PC(:call_function) # comment",
            "#= c =# PC(:call_function)",
            "PC(:call_function; pattern=x[end])",
            "PC(:call_function; pattern=Symbol(\"a\"'))",
            "PC(:call_function; pattern=:x')",
            "PC(:call_function; argc=true ? 1 : 2)",
            "PC(:call_function; pattern=\"\$x\")",
            "PC(:call_function), PC(:assignment)",
            "PC(:call_function; pattern=\"unterminated",
            "PC(:call_function; pattern='\x41(()')",
            "PC(:call_function]",
            # The previous non-Julia forms are no longer read.
            "XPath(\"//call\")",
            "XPath(\"//call\"; file=\"x.jl\", line=9)",
            "PC(:assignment; type=AST(:curly, [:Vector, :Int]))",
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, nothing, false, false, Quote(:x))])",
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, nothing, false, false, Line(1, nothing))])",
            "PC(:execution_function; args=VectorData(:ArgumentSpec, []))",
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, nothing, false, false, UInt8(\"2\"))])",
            "Filtered(PC(:call_function), ())"
        ]
        for text in bad
            @test_throws ArgumentError parse_pointcut(text)
        end
        @test sentinel[] == 0
        @test_throws MethodError PC("PC(:call_function)")
        @test_throws ArgumentError AJ.Weaving._dsl_write(CodecUnknownPointcut())
        @test_throws ArgumentError AJ.Weaving._dsl_write(a & CodecUnknownCondition())
        @test_throws ArgumentError AJ.Weaving._dsl_write(
            AJ.Weaving.PointcutAssignment(nothing, "bad.jl", -1)
        )
        @test_throws ArgumentError AJ.Weaving._dsl_write(
            AJ.Weaving.PointcutAssignmentMutable(nothing, :unknown)
        )
        @test_throws ArgumentError AJ.Weaving._dsl_write(
            AJ.Weaving.PointcutExecutionSyntax("unknown", nothing, "", 0)
        )
        err = try
            parse_pointcut("PC(:call_function; pattern=run(\"calc\"))")
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("pointcut DSL", sprint(showerror, err))
        @test occursin("run is not permitted", sprint(showerror, err))
    end

    @testset "accepted Julia spellings" begin
        same(text, pc) = @test repr(parse_pointcut(text)) == repr(pc)
        same("Pointcut(:call_function, pattern=:f)", PC(:call_function; pattern = :f))
        same("PC(:call_function; pattern=:(f))", PC(:call_function; pattern = :f))
        same(
            "PC(:call_function; pattern=\"\"\"tri\"ple\"\"\")",
            PC(:call_function; pattern = "tri\"ple")
        )
        same(
            "|(PC(:call_function), PC(:assignment), PC(:for))",
            (PC(:call_function) | PC(:assignment)) | PC(:for)
        )
        same(
            "PC(:execution_function; args=Any[ArgumentSpec(:normal, :x, :Int, false, false, nothing)])",
            PC(:execution_function; args = [AType(:Int, :x)])
        )
        same(
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, nothing, false, false, (Int[1, 2], [1, 2.5], UInt8(0x02), Int(3), 1.5f0, 0xff, -Inf))])",
            PC(
                :execution_function;
                args = [
                    ArgumentSpec(
                        :normal,
                        nothing,
                        nothing,
                        false,
                        false,
                        (Int[1, 2], [1.0, 2.5], UInt8(2), 3, 1.5f0, 0xff, -Inf)
                    )
                ]
            )
        )
    end

    @testset "keyword names that are not plain identifiers" begin
        for name in (
            "x-y",
            "x y",
            "end",
            "begin",
            "true",
            "",
            "雪 🐱",
            "a\"b",
            "a\\\"b\\",
            "a\$b#c",
            "x\ny",
            "foo\n",
            "foo!\n"
        )
            condition = RuntimeArgs(; Symbol(name) => :Int)
            pc = roundtrip(PC(:call_function) & condition)
            @test only(pc.conditions) == condition
            @test occursin("var\"", repr(condition))
        end
        micro = PC(:call_function) & RuntimeArgs(; Symbol("µ") => :Int)
        @test_throws ArgumentError AJ.Weaving._dsl_write(micro)
        @test repr(micro) isa String
        # Plain identifiers, Unicode ones included, are written unchanged.
        @test repr(RuntimeArgs(; 雪 = :Int, k! = :String)) ==
              "RuntimeArgs(; k! = :String, 雪 = :Int)"
        text = "(PC(:call_function; pattern=nothing, argc=nothing, file=\"\", line=0) & RuntimeArgs(; var\"x-y\" = :Int))"
        pc = parse_pointcut(text)
        @test only(pc.conditions) == RuntimeArgs(; Symbol("x-y") => :Int)
        @test repr(pc) == text
        @test_throws ArgumentError parse_pointcut(
            "PC(:call_function) & RuntimeArgs(; var\"x\$y\" = :Int, z = \"\$q\")"
        )
    end

    @testset "bounded input" begin
        @test_throws ArgumentError parse_pointcut("#= unterminated")
        @test parse_pointcut(repeat("(", 100) * "PC(:call_function)" * repeat(")", 100)) isa
              AJ.Weaving.PointcutCallFunction
        @test_throws ArgumentError parse_pointcut(repeat("-", 1000) * "1")
        @test_throws ArgumentError parse_pointcut(
            join(fill("PC(:call_function)", 1000), " | ")
        )
        @test_throws ArgumentError parse_pointcut(
            "PC(:call_function; pattern=:x" * repeat(",", 3) * ")"
        )
        # Bound actual tree depth, not the total number of operators. A wide,
        # balanced tree with more than 128 operators is ordinary valid input.
        balanced = "PC(:call_function)"
        for _ = 1:8
            balanced = "(" * balanced * " | " * balanced * ")"
        end
        balanced_pc = parse_pointcut(balanced)
        @test balanced_pc isa UnionPointcut
        @test repr(parse_pointcut(repr(balanced_pc))) == repr(balanced_pc)
        @test_throws ArgumentError parse_pointcut(
            "PC(:call_function)" * repeat(" ", 1_048_576)
        )
        @test_throws ArgumentError AJ.Weaving._dsl_write(
            PC(:call_function; pattern = repeat("x", 1_048_576))
        )
        @test_throws ArgumentError parse_pointcut(
            "PC(:call_function; line=" * string(BigInt(typemax(Int)) + 1) * ")"
        )
        @test_throws ArgumentError parse_pointcut(
            "PC(:call_function; line=" * string(BigInt(typemin(Int)) - 1) * ")"
        )
        @test_throws ArgumentError parse_pointcut(
            "PC(:call_function; line=" * string(BigInt(typemax(UInt128)) + 1) * ")"
        )
        # Delimiters inside quoted data do not consume syntactic nesting.
        roundtrip(PC(:call_function; pattern = repeat("([#=]", 200)))
        roundtrip(PC(:call_function; pattern = repeat("(", 5000)))
        deep = a
        for _ = 1:130
            # Within stores its scope behind the abstract Pointcut boundary;
            # construct deep DATA without first synthesizing 130 nested types.
            deep = a & Within(deep)
        end
        @test_throws ArgumentError AJ.Weaving._dsl_write(deep)
        message(f) =
            try
                f()
                nothing
            catch error
                error isa ArgumentError ? error.msg : error
            end
        # The byte limit is reported only when nothing else in the value fails.
        long =
            PC(:execution_function; args = [AType(Any[repeat("y", 1024) for _ = 1:2000])])
        @test message(() -> AJ.Weaving._dsl_write(long)) ==
              "pointcut DSL: byte limit exceeded"
        @test message(() -> AJ.Weaving._dsl_write(long & CodecUnknownCondition())) ==
              "pointcut DSL: unsupported pointcut condition CodecUnknownCondition"
        @test length(repr(long & CodecUnknownCondition())) > 2_000_000
        flat(n) = "|(" * join(fill("PC(:call_function)", n), ", ") * ")"
        @test parse_pointcut(flat(100)) isa UnionPointcut
        for text in (flat(128), flat(129), flat(1000), "((" * flat(200) * "))")
            @test message(() -> parse_pointcut(text)) ==
                  "pointcut DSL: nesting limit exceeded"
        end
        for text in ("Tagged(" * flat(200) * ")", flat(200) * " | 1")
            @test message(() -> parse_pointcut(text)) ==
                  "pointcut DSL: nesting limit exceeded"
        end
        @test message(() -> parse_pointcut("Tagged(" * flat(20) * ")")) ==
              "pointcut DSL: Tagged expects one Symbol argument"
        @test startswith(
            message(() -> parse_pointcut(flat(20) * " | 1")),
            "pointcut DSL: |: "
        )
        keywords(n) = join(("k$i = :Int" for i = 1:n), ", ")
        for (n, again) in ((15, 15), (16, 16), (16, 1), (100, 50))
            text =
                "PC(:call_function) & RuntimeArgs(; " *
                keywords(n) *
                ", k$again = 1, k2 = 2)"
            @test message(() -> parse_pointcut(text)) ==
                  "pointcut DSL: duplicate keyword k$again"
        end
        @test length(
            only(
                parse_pointcut("PC(:call_function) & RuntimeArgs(; " * keywords(100) * ")").conditions
            ).keywords
        ) == 100
        @test message(
            () -> parse_pointcut(
                "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, nothing, false, false, Symbol[:x, 1])])"
            )
        ) == "pointcut DSL: the elements cannot be stored in Symbol[...]"
        @test message(
            () -> parse_pointcut(SubString("PC(:call_function)" * repeat(" ", 1_048_576)))
        ) == "pointcut DSL: byte limit exceeded"
        crowded = PC(:execution_function; args = [AType(Any[1 for _ = 1:100_001])])
        @test_throws ArgumentError AJ.Weaving._dsl_write(crowded)
        @test_throws ArgumentError parse_pointcut(
            "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, nothing, false, false, Any[" *
            repeat("1, ", 100_001) *
            "])])"
        )
    end

    @testset "deep syntax is rejected before the parser recurses" begin
        # Run on a task with the default stack, smaller than the main thread's.
        # JuliaSyntax recovers from its own stack overflow by logging an error and
        # reparsing with the old parser, so any log record counts as a failure.
        outcome(text) = fetch(
            schedule(
                Task(
                    () -> begin
                        logger = Test.TestLogger(; min_level = Base.CoreLogging.Debug)
                        result = Base.CoreLogging.with_logger(logger) do
                            try
                                parse_pointcut(text)
                                :accepted
                            catch error
                                error isa ArgumentError ? :rejected : error
                            end
                        end
                        isempty(logger.logs) ? result : :parser_overflow
                    end
                )
            )
        )
        for (open, close) in (
            ("(", ")"),
            ("[", "]"),
            ("Any[", "]"),
            ("(1, ", ")"),
            ("f(", ")"),
            ("- ", ""),
            ("!", ""),
            ("a^", ""),
            ("a = ", ""),
            ("a, ", ""),
            (":", ""),
            ("\$", ""),
            ("x -> ", ""),
            ("begin ", " end"),
            ("begin; ", "; end"),
            ("(begin; ", "; end)"),
            ("if a; ", "; end"),
            ("[x for x in ", "]"),
            ("\"\$(", ")\""),
            ("@m ", ""),
            ("a.", ""),
            ("a'", ""),
            ("a | ", ""),
            ("(a; ", ")"),
            ("f()", "")
        )
            for n in (300, 1_000, 5_000, 50_000)
                text = repeat(open, n) * "PC(:call_function)" * repeat(close, n)
                @test outcome(text) in (:accepted, :rejected)
            end
        end
        @test outcome(repeat("f()", 100_000)) == :rejected
        @test outcome(repeat("(", 600) * repeat(")", 600)) == :rejected
        @test outcome(repeat("(", 10) * "]" * repeat(")", 10)) == :rejected
    end

    @testset "display uses the same syntax" begin
        pc = a & Tagged(:t) & RuntimeArgs(:Int; k = :String) & CFlow(b)
        @test sprint(show, pc) == repr(pc)
        @test string(pc) == repr(pc)
        @test !isdefined(AspectWeaver, :to_dsl)
        @test_throws MethodError convert(String, pc)
        @test sprint(show, Tagged(:t)) == "Tagged(:t)"
        @test sprint(show, CFlow(b)) == "CFlow(" * repr(b) * ")"
        @test sprint(show, RuntimeArgs(:Int, :...; k = :String)) ==
              "RuntimeArgs(:Int, Symbol(\"...\"); k = :String)"
        @test sprint(show, RuntimeIf(:(Main.ready))) == "RuntimeIf(:(Main.ready))"
        # Extension pointcuts keep their own display, also inside built-in ones.
        @test endswith(sprint(show, CodecUnknownPointcut()), "CodecUnknownPointcut()")
        @test sprint(show, CodecLabeledPointcut()) == "labeled"
        union = sprint(show, a | CodecUnknownPointcut())
        @test startswith(union, "(" * repr(a) * " | ")
        @test endswith(union, "CodecUnknownPointcut())")
        filtered = sprint(show, a & CodecUnknownCondition())
        @test startswith(filtered, "(" * repr(a) * " & ")
        @test endswith(filtered, "CodecUnknownCondition())")
        @test sprint(show, a | CodecLabeledPointcut()) == "(" * repr(a) * " | labeled)"
        # Display never throws for values that the strict writer rejects.
        invalid = AJ.Weaving.PointcutAssignment(nothing, "bad.jl", -1)
        @test occursin("line=-1", sprint(show, invalid))
        lined = PC(
            :execution_function;
            args = [
                ArgumentSpec(
                    :normal,
                    nothing,
                    Expr(:block, LineNumberNode(1, :x)),
                    false,
                    false,
                    nothing
                )
            ]
        )
        @test !isempty(sprint(show, lined))
    end

    @testset "display marks cycles and bounds depth" begin
        # On its own task, so that a recursion without end fails this test only.
        shown(x) = fetch(schedule(Task(() -> sprint(show, x))))
        spec(expression) = ArgumentSpec(:normal, :x, nothing, false, false, expression)
        with_data(x) = PC(:execution_function; args = [spec(x)])
        mark = "#= circular reference =#"
        itself = Any[]
        push!(itself, itself)
        text = shown(with_data(itself))
        @test occursin("Any[$mark]", text)
        @test count(mark, text) == 1
        @test_throws ArgumentError AJ.Weaving._dsl_write(with_data(itself))
        # A cycle through several objects, one of them an argument specification.
        first_part = Any[]
        second_part = Any[spec(:inner)]
        push!(first_part, :head, second_part)
        push!(second_part, first_part)
        text = shown(with_data(first_part))
        @test occursin(
            "false, Any[:head, Any[ArgumentSpec(:normal, :x, nothing, false, false, :inner), $mark]])",
            text
        )
        @test count(mark, text) == 1
        @test_throws ArgumentError AJ.Weaving._dsl_write(with_data(first_part))
        # A cycle through an immutable argument is marked at its mutable holder.
        holder = Any[]
        push!(holder, spec(holder))
        text = shown(with_data(holder))
        @test occursin(
            "args=ArgumentSpec[ArgumentSpec(:normal, :x, nothing, false, false, Any[ArgumentSpec(:normal, :x, nothing, false, false, $mark)])]",
            text
        )
        # Shared data without a cycle is written in full at each place.
        shared = Any[1, :s]
        pc = with_data(Any[shared, shared])
        @test !occursin(mark, shown(pc))
        @test shown(pc) == repr(with_data(Any[Any[1, :s], Any[1, :s]]))
        @test parse_pointcut(AJ.Weaving._dsl_write(pc)) isa AJ.PointcutExecutionFunction
        # Data too deep for the format is cut short in display, and still rejected.
        deep = Any[]
        for _ = 1:100_000
            deep = Any[deep]
        end
        text = shown(with_data(deep))
        @test occursin("…", text)
        @test endswith(text, ")")
        @test_throws ArgumentError AJ.Weaving._dsl_write(with_data(deep))

        for combine in (|, &)
            deep = a
            for _ = 1:20_000
                deep = combine(deep, a)
            end
            text = shown(deep)
            @test occursin("…", text)
            @test ncodeunits(text) < 100_000
            @test_throws ArgumentError AJ.Weaving._dsl_write(deep)
            @test occursin("…", shown(CFlow(deep)))
        end
    end
end

@testset "Except in the pointcut DSL" begin
    AJ = AspectWeaver
    roundtrip(pc) = begin
        text = repr(pc)
        restored = parse_pointcut(text)
        @test repr(restored) == text
        @test AJ.Weaving._dsl_write(pc) == text
        @test isequal(codec_snapshot(restored), codec_snapshot(pc))
        evaluated = Core.eval(CodecEvalModule, Meta.parse(text))
        @test isequal(codec_snapshot(evaluated), codec_snapshot(pc))
        restored
    end
    a = PC(:call_function; pattern = :a, file = "a.jl", line = 4)
    b = PC(:assignment; pattern = :b)
    c = PC(:xpath; xpath = "//function", file = "c.jl", line = 8)
    @test repr(Except(a, b)) == "Except(" * repr(a) * ", " * repr(b) * ")"
    for pc in (
        Except(a, b),
        Except(a | b, c),
        Except(a, b | c & a),
        Except(Except(a, b), Except(c, a)),
        Except(a, b) & Tagged(:t),
        Except(a & Within(Except(PC(:module), PC(:module; pattern = :M))), b),
        Except(a & RuntimeArgs(:Int) & CFlow(b), c),
        (Except(a, b) | c) & a
    )
        roundtrip(pc)
    end
    @test parse_pointcut(repr(Except(a, b))).file == "a.jl"
    @test parse_pointcut(
        "Except(PC(:call_function), PC(:call_function; pattern=:f)) & Tagged(:t)"
    ) isa AJ.FilteredPointcut
    for exclude in (
        "PC(:call_function) & RuntimeIf(:p)",
        "PC(:call_function) & RuntimeArgs(:Int)",
        "PC(:call_function) & CFlow(PC(:execution_function))",
        "PC(:call_function) | PC(:assignment) & CFlowBelow(PC(:execution_function))",
        "Except(PC(:call_function) & RuntimeIf(:p), PC(:assignment))"
    )
        text = "Except(PC(:call_function), " * exclude * ")"
        err = try
            parse_pointcut(text)
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test occursin("dynamic", err.msg)
    end
    for text in (
        "Except(PC(:call_function))",
        "Except(PC(:call_function), Tagged(:t))",
        "Except(PC(:call_function), PC(:assignment); x=1)"
    )
        @test_throws ArgumentError parse_pointcut(text)
    end
    # The strict writer rejects what it cannot write, also inside Except.
    @test_throws ArgumentError AJ.Weaving._dsl_write(Except(a, CodecUnknownPointcut()))
    @test endswith(
        sprint(show, Except(a, CodecUnknownPointcut())),
        "CodecUnknownPointcut())"
    )
end

@testset "fatal exceptions while reading back DSL text" begin
    pc = PC(
        :execution_function;
        args = [
            ArgumentSpec(:normal, nothing, nothing, false, false, :(g(codec_parse_marker)))
        ]
    )
    # The swapped parser fails only on the checked text, so nothing else is affected.
    original = Core._parse
    write_with(err) =
        try
            Core._setparser!(
                (text, args...) ->
                    occursin("codec_parse_marker", text) ? throw(err) :
                    original(text, args...)
            )
            AspectWeaver.Weaving._dsl_write(pc)
        finally
            Core._setparser!(original)
        end
    @test_throws InterruptException write_with(InterruptException())
    err = try
        write_with(ErrorException("parser failed"))
    catch caught
        caught
    end
    @test err isa ArgumentError
    @test occursin("does not read back", sprint(showerror, err))
    @test AspectWeaver.Weaving._dsl_write(pc) isa String
end

@testset "Conditions saved and read back on their own" begin
    AJ = AspectWeaver
    call = PC(:call_function; pattern = :load_item)
    entry = PC(:execution_function; pattern = :entry)
    file = normpath(abspath("codec_condition.jl"))
    conditions = Any[
        Tagged(:tracked),
        Tagged(Symbol("追跡")),
        NamePrefix("load_"),
        Broadcasting(true),
        ModulePath((:App, :Storage)),
        WithinModule((:App,)),
        Within(call | entry),
        Within(call & Tagged(:t)),
        CFlow(entry),
        CFlowBelow(entry & NamePrefix("e")),
        RuntimeArgs(:Int; k = :String),
        RuntimeArgs(:Int, :...),
        RuntimeArgs(),
        RuntimeIf(:(Main.ready)),
        InSourceFile(file),
        AtSource(file; first_line = 2, last_line = 5),
        HasWhereUpperBound(:Real),
        HasWhereUpperBound(:(Vector{Int}); parameter = :T)
    ]
    for c in conditions
        text = string(c)
        @test text == repr(c) == sprint(show, c)
        restored = parse_condition(text)
        @test restored isa PointcutCondition
        @test typeof(restored) === typeof(c)
        @test restored == c
        @test isequal(codec_snapshot(restored), codec_snapshot(c))
        @test string(restored) == text
        # Evaluated after `using AspectWeaver`, the text builds an equal condition.
        @test Core.eval(CodecEvalModule, Meta.parse(text)) == c
        @test AJ.Weaving._dsl_write(c) == text
        # The same text, joined to a pointcut, reads back through parse_pointcut.
        base = c isa ModulePath ? PC(:module) : call
        @test parse_pointcut(string(base & restored)) == base & c
    end
    @test parse_condition(SubString("xTagged(:t)", 2)) == Tagged(:t)
    @test parse_condition("  Tagged( :t )  ") == Tagged(:t)

    # Every read of a control-flow condition owns fresh state; one value read once
    # shares its state between every pointcut that uses it.
    flow = CFlow(entry)
    first_read = parse_condition(string(flow))
    second_read = parse_condition(string(flow))
    @test first_read == flow == second_read
    @test first_read.id != flow.id && first_read.id != second_read.id
    left = call & first_read
    right = PC(:call_function; pattern = :save_item) & first_read
    @test left.conditions[1].id == right.conditions[1].id == first_read.id

    message(f) =
        try
            f()
            nothing
        catch err
            err isa ArgumentError || rethrow()
            err.msg
        end
    # Other roots are rejected; parse_pointcut keeps rejecting a bare condition.
    @test startswith(
        message(() -> parse_condition("PC(:call_function)")),
        "pointcut DSL: expected a PointcutCondition, got a "
    )
    @test message(() -> parse_pointcut("Tagged(:x)")) ==
          "pointcut DSL: expected a Pointcut, got a Tagged"
    for text in (
        "PC(:call_function) & Tagged(:x)",
        "Tagged(:x) & Tagged(:y)",
        "Tagged(:x) | Tagged(:y)",
        "(Tagged(:x), Tagged(:y))",
        "[Tagged(:x)]",
        ":x",
        "1",
        "nothing",
        "",
        "Tagged(:x); Tagged(:y)",
        "Tagged(:x) Tagged(:y)",
        "Tagged(x)",
        "Tagged(:x, :y)",
        "CodecUnknownCondition()",
        "DynamicCondition()",
        "Tagged(codec_side_effect())",
        "begin Tagged(:x) end",
        "Tagged(:x) # comment",
        "Tagged(Symbol(\"\$(codec_side_effect())\"))",
        "@eval Tagged(:x)",
        "Within(Tagged(:x))",
        "CFlow(PC(:call_function) & RuntimeIf(:(Main.ready)))",
        "AtSource(\"relative.jl\"; first_line = 1)",
        "RuntimeIf(:(\$(codec_side_effect())))"
    )
        @test_throws ArgumentError parse_condition(text)
    end
    @test CodecSideEffectSentinel[] == 0

    # The limits are the ones parse_pointcut applies.
    bytes = AJ.Weaving._DSL_BYTES
    @test message(() -> parse_condition("Tagged(:x)" * repeat(" ", bytes))) ==
          "pointcut DSL: byte limit exceeded"
    @test message(() -> parse_condition(SubString(repeat(" ", bytes + 1), 1))) ==
          "pointcut DSL: byte limit exceeded"
    @test message(
        () -> parse_condition(repeat("(", 600) * "Tagged(:x)" * repeat(")", 600))
    ) == "pointcut DSL: nesting limit exceeded"
    nested(n) = repeat("(", n) * "PC(:call_function)" * repeat(")", n)
    deep = "Within(" * nested(100) * ")"
    @test parse_condition(deep) == Within(PC(:call_function))
    deep_pc(n) = foldl((p, _) -> Except(p, call), 1:n; init = call)
    @test message(() -> parse_condition(string(Within(deep_pc(200))))) ==
          message(() -> parse_pointcut(string(call & Within(deep_pc(200)))))
    @test message(() -> parse_condition(string(Within(deep_pc(200))))) isa String

    # The strict writer rejects what it cannot write; display still prints it.
    @test_throws ArgumentError AJ.Weaving._dsl_write(CodecUnknownCondition())
    @test_throws ArgumentError AJ.Weaving._dsl_write(Within(CodecUnknownPointcut()))
    @test endswith(sprint(show, Within(CodecUnknownPointcut())), "CodecUnknownPointcut())")
    @test !isdefined(AspectWeaver, :to_dsl)
end

@testset "RuntimeIf bound to a provider module is shown but not written" begin
    provider = Module(:CodecProvider53)
    bound = RuntimeIf(GlobalRef(provider, :accept))
    shown = "RuntimeIf(GlobalRef(" * sprint(show, provider) * ", :accept))"
    @test sprint(show, bound) == shown
    pc = PC(:call_function) & bound
    @test occursin(shown, repr(pc))
    expected =
        "pointcut DSL: RuntimeIf bound to the module " *
        sprint(show, provider) *
        " cannot be written: read back, the text would resolve :accept by name " *
        "instead of in that module object"
    for value in (bound, pc, Except(pc, PC(:assignment)))
        err = try
            AspectWeaver.Weaving._dsl_write(value)
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError && err.msg == expected
    end
    # The displayed text is not a DSL value; names stay as written for other forms.
    @test_throws ArgumentError parse_pointcut(repr(pc))
    for c in (RuntimeIf(:accept), RuntimeIf(:(Main.accept)))
        @test parse_condition(repr(c)) == c
        @test AspectWeaver.Weaving._dsl_write(c) == repr(c)
    end
end

@testset "Per-call DSL limits" begin
    W = AspectWeaver.Weaving
    L = PointcutDSLLimits
    message(f) =
        try
            f()
            nothing
        catch error
            error isa ArgumentError ? error.msg : error
        end
    bytes_error = "pointcut DSL: byte limit exceeded"
    nodes_error = "pointcut DSL: node limit exceeded"
    depth_error = "pointcut DSL: nesting limit exceeded"
    # The first `n` in `range` for which `f(n)` succeeds; the one before fails.
    boundary(f, range) = findfirst(n -> isnothing(message(() -> f(n))), range)

    @testset "defaults and validation" begin
        d = L()
        @test (d.max_bytes, d.max_nodes, d.max_depth, d.max_parse_depth) ==
              (W._DSL_BYTES, W._DSL_NODES, W._DSL_DEPTH, W._DSL_SCAN_DEPTH)
        @test L(max_bytes = 64 * 1024, max_nodes = 5000, max_depth = 64).max_depth == 64
        @test L(max_bytes = 10).max_nodes == W._DSL_NODES
        # The first version only tightens the defaults.
        for keywords in (
            (max_bytes = W._DSL_BYTES + 1,),
            (max_nodes = W._DSL_NODES + 1,),
            (max_depth = W._DSL_DEPTH + 1,),
            (max_parse_depth = W._DSL_SCAN_DEPTH + 1,),
            (max_bytes = 0,),
            (max_nodes = -1,),
            (max_depth = 0,),
            (max_parse_depth = 0,)
        )
            @test_throws ArgumentError L(; keywords...)
        end
        @test_throws TypeError L(; max_bytes = 1.5)
        @test isequal(L(max_nodes = 7), L(max_nodes = 7))
        @test :PointcutDSLLimits in names(AspectWeaver)
    end

    pc = PC(:call_function; pattern = :load_item) & Tagged(:tracked)
    text = repr(pc)
    condition = Within(PC(:module))
    condition_text = repr(condition)

    @testset "omitting limits keeps the earlier behavior" begin
        @test parse_pointcut(text; limits = L()) == parse_pointcut(text) == pc
        @test parse_condition(condition_text; limits = L()) == condition
        @test W._dsl_write(pc, L()) == W._dsl_write(pc) == text
    end

    @testset "bytes, just inside and just outside" begin
        n = ncodeunits(text)
        @test parse_pointcut(text; limits = L(max_bytes = n)) == pc
        @test message(() -> parse_pointcut(text; limits = L(max_bytes = n - 1))) ==
              bytes_error
        @test message(
            () -> parse_pointcut(SubString(" " * text, 2); limits = L(max_bytes = n - 1))
        ) == bytes_error
        @test W._dsl_write(pc, L(max_bytes = n)) == text
        @test message(() -> W._dsl_write(pc, L(max_bytes = n - 1))) == bytes_error
        m = ncodeunits(condition_text)
        @test parse_condition(condition_text; limits = L(max_bytes = m)) == condition
        @test message(
            () -> parse_condition(condition_text; limits = L(max_bytes = m - 1))
        ) == bytes_error
    end

    @testset "Unicode text is limited by bytes, not characters" begin
        wide = PC(:call_function; pattern = "読込み" ^ 20)
        unicode = repr(wide)
        n = ncodeunits(unicode)
        @test length(unicode) < n
        @test parse_pointcut(unicode; limits = L(max_bytes = n)) == wide
        @test message(() -> parse_pointcut(unicode; limits = L(max_bytes = n - 1))) ==
              bytes_error
        @test message(
            () -> parse_pointcut(unicode; limits = L(max_bytes = length(unicode)))
        ) == bytes_error
        @test W._dsl_write(wide, L(max_bytes = n)) == unicode
        @test message(() -> W._dsl_write(wide, L(max_bytes = n - 1))) == bytes_error
    end

    deep_pc(k) = foldl((p, _) -> Except(p, PC(:assignment)), 1:k; init = pc)
    deep = deep_pc(6)
    deep_text = repr(deep)

    @testset "nodes, just inside and just outside" begin
        write_at = boundary(k -> W._dsl_write(deep, L(max_nodes = k)), 1:2000)
        read_at =
            boundary(k -> parse_pointcut(deep_text; limits = L(max_nodes = k)), 1:2000)
        @test !isnothing(write_at) && write_at > 1 && !isnothing(read_at) && read_at > 1
        @test message(() -> W._dsl_write(deep, L(max_nodes = write_at - 1))) == nodes_error
        @test message(
            () -> parse_pointcut(deep_text; limits = L(max_nodes = read_at - 1))
        ) == nodes_error
        # What the reader accepts, the writer writes under the same limits.
        @test read_at >= write_at
        @test parse_pointcut(deep_text; limits = L(max_nodes = read_at)) == deep
    end

    @testset "depth, just inside and just outside" begin
        write_at = boundary(k -> W._dsl_write(deep, L(max_depth = k)), 1:W._DSL_DEPTH)
        read_at = boundary(
            k -> parse_pointcut(deep_text; limits = L(max_depth = k)),
            1:W._DSL_DEPTH
        )
        @test !isnothing(write_at) && write_at > 1 && !isnothing(read_at) && read_at > 1
        @test message(() -> W._dsl_write(deep, L(max_depth = write_at - 1))) == depth_error
        @test message(
            () -> parse_pointcut(deep_text; limits = L(max_depth = read_at - 1))
        ) == depth_error
        @test read_at >= write_at
        # A deeper value needs a deeper limit.
        deeper = repr(deep_pc(12))
        @test message(() -> parse_pointcut(deeper; limits = L(max_depth = read_at))) ==
              depth_error
        # A flat `|(...)` chain nests one level per operand.
        flat(k) = "|(" * join(fill("PC(:call_function)", k), ", ") * ")"
        @test message(() -> parse_pointcut(flat(9); limits = L(max_depth = 8))) ==
              depth_error
        @test parse_pointcut(flat(9)) isa UnionPointcut
    end

    @testset "parse depth is checked before Meta.parse" begin
        # Invalid syntax inside the brackets: only the scan can report the depth.
        invalid = repeat("(", 40) * "1 2" * repeat(")", 40)
        @test startswith(
            message(() -> parse_pointcut(invalid)),
            "pointcut DSL: invalid Julia syntax"
        )
        @test message(() -> parse_pointcut(invalid; limits = L(max_parse_depth = 20))) ==
              depth_error
        nested(k) = repeat("(", k) * "PC(:call_function)" * repeat(")", k)
        at = boundary(
            s -> parse_pointcut(nested(10); limits = L(max_parse_depth = s)),
            1:W._DSL_SCAN_DEPTH
        )
        @test !isnothing(at) && at > 1
        @test message(
            () -> parse_pointcut(nested(10); limits = L(max_parse_depth = at - 1))
        ) == depth_error
        @test message(
            () -> parse_condition(
                "Within(" * nested(10) * ")";
                limits = L(max_parse_depth = at - 1)
            )
        ) == depth_error
    end

    @testset "limits are per call and leave the defaults alone" begin
        tight = L(max_bytes = ncodeunits(text) - 1)
        results = fetch.([
            Threads.@spawn(
                isodd(i) ? message(() -> parse_pointcut(text; limits = tight)) :
                parse_pointcut(text)
            ) for i = 1:16
        ])
        @test all(r -> r == bytes_error, results[1:2:end])
        @test all(r -> r == pc, results[2:2:end])
        @test (W._DSL_BYTES, W._DSL_NODES, W._DSL_DEPTH, W._DSL_SCAN_DEPTH) ==
              (1_048_576, 100_000, 128, 512)
        @test repr(deep_pc(130)) isa String # display ignores the strict limits
    end
end

@testset "Pre-scan reads chars, string macros and quoted keywords after operators" begin
    base = PC(:execution_function; pattern = :f)
    several_escapes = reinterpret(Char, 0xc0800000)
    for condition in (
        HasWhereUpperBound(:(Val{!'a'})),
        HasWhereUpperBound(:(Val{1:'b'})),
        HasWhereUpperBound(:(Val{-'a'})),
        HasWhereUpperBound(:(a => :end)),
        HasWhereUpperBound(:(Val{:a => :begin})),
        HasWhereUpperBound(:(Val{r"^a$"})),
        HasWhereUpperBound(:(Val{raw"a$b"})),
        HasWhereUpperBound(:(Val{$several_escapes})),
        HasKeyword(:k; type = :(Val{!'a'}))
    )
        pc = base & condition
        text = repr(pc)
        restored = parse_pointcut(text)
        @test repr(restored) == text
        # A string macro call carries the line of its source; the text has none.
        lineless(x) =
            x isa Tuple && !isempty(x) && x[1] === :line ? (:line,) :
            x isa Tuple || x isa AbstractVector ? map(lineless, x) : x
        @test isequal(lineless(codec_snapshot(restored)), lineless(codec_snapshot(pc)))
    end
    # An adjoint is still rejected before parsing.
    @test_throws ArgumentError parse_pointcut("PC(:call_function; pattern=x')")
end

@testset "Read values are readable again under the same limits" begin
    # Chains of conditions and of one operator are written flat, so their written
    # form needs no more parse depth than the flat text that was read.
    chain(n) = "(&)(PC(:call_function), " * join(["Tagged(:t$i)" for i = 1:n], ", ") * ")"
    union(n) = "|(" * join(["PC(:call_function; pattern = :f$i)" for i = 1:n], ", ") * ")"
    for text in (chain(10), chain(85), chain(120), union(100))
        value = parse_pointcut(text)
        @test string(parse_pointcut(string(value))) == string(value)
        @test isequal(parse_pointcut(string(value)), value)
    end
    # Beyond the interpretation depth the written chain cannot be read, so the
    # call form is rejected when read instead of failing on the way back.
    for text in (chain(125), chain(200), union(126), union(127))
        @test_throws ArgumentError parse_pointcut(text)
    end
    three = string(parse_pointcut(chain(3)))
    @test startswith(three, "(PC(") && !occursin("((", three)
    @test endswith(three, " & Tagged(:t1) & Tagged(:t2) & Tagged(:t3))")
    a, b, c = (PC(:call_function; pattern = Symbol(:f, i)) for i = 1:3)
    @test string(a | b | c) == "($a | $b | $c)"
    @test string(a | (b | c)) == "($a | ($b | $c))"
    @test string((a & b) | c) == "(($a & $b) | $c)"
    # Under any limits, a value that reads is readable again under the same limits.
    for limits in (
            (PointcutDSLLimits(max_parse_depth = d) for d in (12, 16, 24))...,
            (PointcutDSLLimits(max_depth = d) for d in (2, 3, 4, 6))...
        ),
        text in (chain(2), chain(3), chain(4), union(3), "Except($a, $b)")

        value = try
            parse_pointcut(text; limits)
        catch err
            err isa ArgumentError || rethrow()
            nothing
        end
        isnothing(value) && continue
        @test string(parse_pointcut(string(value); limits)) == string(value)
    end
end

@testset "Quoted non-identifier Symbols read back as the same Symbol" begin
    for name in ("a b", "", "true")
        T = Meta.parse("Val{:var\"$name\"}")
        @test T.args[2] == QuoteNode(Symbol(name))
        pc = PC(:execution_function; args = [AType(T)])
        @test occursin(":var\"$name\"", repr(pc))
        back = parse_pointcut(repr(pc))
        @test isequal(back, pc)
        @test repr(back) == repr(pc)
    end
    # Identifiers and operators keep their plain form.
    plain = PC(:execution_function; args = [AType(:(Val{:x})), AType(:(Val{:+}))])
    @test occursin("Val{:x}", repr(plain)) && occursin("Val{:+}", repr(plain))
    @test isequal(parse_pointcut(repr(plain)), plain)
    # Selection of both agrees.
    program = Expr(:block, :(f(x::Val{:var"a b"}) = 1), :(g(x::Val{Symbol("a b")}) = 2))
    spaced = PC(:execution_function; args = [AType(Meta.parse("Val{:var\"a b\"}"))])
    for selector in (spaced, parse_pointcut(repr(spaced)))
        occurrences = select_joinpoints(program, selector).occurrences
        @test length(occurrences) == 1
        @test first(only(occurrences).location.position) == 1
    end
end

@testset "Invalid UTF-8 is an ArgumentError for both readers" begin
    overlong = String([0xc0, 0x80])
    @test_throws ArgumentError parse_pointcut("PC(:call_function)" * overlong)
    @test_throws ArgumentError parse_pointcut("PC(:call_" * overlong * "function)")
    @test_throws ArgumentError parse_condition("Tagged(:a)" * overlong)
    @test_throws ArgumentError parse_pointcut("PC(:call_function)" * String([0xff]))
end

@testset "Display never raises for keyword names" begin
    invalid = Symbol(String([0xff]))
    condition = RuntimeArgs(; invalid => :Int)
    @test occursin("var\"", repr(condition))
    @test repr(PC(:call_function) & condition) isa String
end

@testset "Field and macro names that are not identifiers keep their form" begin
    for T in (:(typeof(a.var"x y")), :(Val{Base.var"@x"}), :(Val{a.var"x y".var"@m"}))
        pc = PC(:execution_function; args = [AType(T, :z)])
        text = repr(pc)
        @test !occursin("Expr(", text)
        @test occursin("var\"", text)
        @test isequal(parse_pointcut(text), pc)
    end
    # A placeholder that already occurs in the text is avoided.
    T = :(Val{(:var"a b", :__aop_quoted_1__)})
    pc = PC(:execution_function; args = [AType(T, :z)])
    @test isequal(parse_pointcut(repr(pc)), pc)
    @test occursin(":var\"a b\"", repr(pc)) && occursin(":__aop_quoted_1__", repr(pc))
end

@testset "Quoted dollar and question mark read back" begin
    for sym in (:$, :?)
        pc = PC(:execution_function; args = [AType(Expr(:call, :f, QuoteNode(sym)), :z)])
        text = AspectWeaver.Weaving._dsl_write(pc)
        @test text == repr(pc)
        @test isequal(parse_pointcut(text), pc)
    end
end

@testset "Quoted adjoint operators read back" begin
    for sym in (Symbol("'"), Symbol(".'"))
        pc = PC(:execution_function; args = [AType(Expr(:curly, :Val, QuoteNode(sym)), :z)])
        text = AspectWeaver.Weaving._dsl_write(pc)
        @test text == repr(pc)
        @test isequal(parse_pointcut(text), pc)
    end
end

@testset "Symbols the parser normalizes are displayed as unreadable" begin
    for sym in (Symbol("·"), Symbol("µ"), Symbol("−"))
        pc = PC(:execution_function; args = [AType(Expr(:call, :f, QuoteNode(sym)), :z)])
        text = repr(pc)
        @test occursin(":(\$(", text)
        @test_throws ArgumentError parse_pointcut(text)
        @test_throws ArgumentError AspectWeaver.Weaving._dsl_write(pc)
    end
end

@testset "Display of ordinary quoted expressions is the plain repr" begin
    big = Expr(:call, :f, (Symbol("a", i) for i = 1:2000)...)
    pc = PC(:execution_function; args = [AType(big, :z)])
    @test occursin(repr(big), repr(pc))
    @test isequal(parse_pointcut(repr(pc)), pc)
end

@testset "Many quoted symbols needing var form display in one pass" begin
    many = Expr(:call, :g, (Expr(:tuple, i, QuoteNode(Symbol("a ", i))) for i = 1:300)...)
    pc = PC(:execution_function; args = [AType(many, :z)])
    text = repr(pc)
    @test count(":var\"a ", text) == 300
    @test !occursin("__aop_quoted_", text)
    @test isequal(parse_pointcut(text), pc)
end

@testset "Quoted Symbol placeholders avoid long and Unicode collisions" begin
    for name in (
        "α__aop_quoted_" * repeat("_", 4096),
        "__aop_quoted___aop_quoted_",
        "🙂__aop_quoted___"
    )
        type = Expr(
            :curly,
            :Val,
            Expr(:tuple, QuoteNode(Symbol("a b")), QuoteNode(Symbol(name)))
        )
        pc = PC(:execution_function; args = [AType(type)])
        text = repr(pc)
        @test isequal(parse_pointcut(text), pc)
        @test repr(parse_pointcut(text)) == text
    end
    # Text that already holds the candidate prefixes selects another one.
    for name in ("__aop_quoted_0_", "__aop_quoted_0_1__", "__aop_quoted_00_")
        call = Expr(:call, :g, QuoteNode(Symbol(name)), QuoteNode(Symbol("a b")))
        pc = PC(:execution_function; args = [AType(call, :x)])
        text = repr(pc)
        @test occursin(":var\"a b\"", text) && occursin(name, text)
        @test isequal(parse_pointcut(text), pc)
    end
end

@testset "Quoted Symbol placeholders stay short beside a long collision" begin
    function placeholder_case(n)
        collision = QuoteNode(Symbol("__aop_quoted_" * repeat("_", n)))
        symbols = (QuoteNode(Symbol("a ", i)) for i = 1:n)
        PC(:execution_function; args = [AType(Expr(:call, :g, collision, symbols...), :x)])
    end
    repr(placeholder_case(8))
    pc = placeholder_case(4096)
    bytes = @allocated repr(pc)
    # A prefix as long as the collision text would need about 16 MiB in names alone.
    @test bytes < 12_000_000
    @test isequal(parse_pointcut(repr(pc)), pc)
end

@testset "Displayed quoted syntax marks cycles and bounds depth" begin
    AJ = AspectWeaver
    # On its own task, so that a recursion without end fails this test only.
    shown(x) = fetch(schedule(Task(() -> sprint(show, x))))
    with_expression(x) = PC(
        :execution_function;
        args = [ArgumentSpec(:normal, :x, nothing, false, false, x)]
    )
    mark = "#= circular reference =#"

    cyclic = Expr(:call, :f, :y)
    push!(cyclic.args, cyclic)
    text = shown(with_expression(cyclic))
    @test occursin("f(y, $mark)", text)
    @test count(mark, text) == 1
    @test_throws ArgumentError AJ.Weaving._dsl_write(with_expression(cyclic))

    # A cycle that leaves through a QuoteNode, entered from either side.
    outer = Expr(:call, :g)
    quoted = QuoteNode(outer)
    push!(outer.args, quoted)
    @test occursin(mark, shown(with_expression(outer)))
    @test occursin(mark, shown(with_expression(quoted)))

    deep = :x
    for _ = 1:100_000
        deep = Expr(:call, :f, deep)
    end
    text = shown(with_expression(deep))
    @test occursin("…", text)
    @test ncodeunits(text) < 100_000
    @test_throws ArgumentError AJ.Weaving._dsl_write(with_expression(deep))

    deep_quote = QuoteNode(:x)
    for _ = 1:100_000
        deep_quote = QuoteNode(deep_quote)
    end
    @test occursin("…", shown(with_expression(deep_quote)))

    # A cut value cannot read back as the original.
    @test_throws ArgumentError parse_pointcut(shown(with_expression(cyclic)))

    # A subtree that occurs twice is no cycle and reads back in full.
    shared = :(h(1))
    pc = with_expression(Expr(:call, :g, shared, shared))
    @test !occursin(mark, shown(pc))
    @test isequal(parse_pointcut(shown(pc)), pc)
end

@testset "Nested variadic DSL pointcuts stop before recursive constructors" begin
    large = "|(" * join(fill("PC(:call_function)", 40_000), ",") * ")"
    for text in (
        "Within(" * large * ")",
        "Except(PC(:module)," * large * ")",
        "PC(:call_function)&Within(" * large * ")"
    )
        error = try
            startswith(text, "Within") ? parse_condition(text) : parse_pointcut(text)
            nothing
        catch err
            err
        end
        @test error isa ArgumentError
        @test occursin("nesting limit exceeded", sprint(showerror, error))
    end
    partial = "|(" * join(fill("PC(:call_function)", 100), ",") * ")"
    composed = "Within(|(" * join(fill(partial, 100), ",") * "))"
    @test_throws ArgumentError parse_condition(composed)
    @test parse_condition("Within(|(PC(:call_function),PC(:module)))") ==
          Within(PC(:call_function) | PC(:module))
    @test_throws ArgumentError parse_condition("Within(|(PC(:call_function),Tagged(:x)))")
end

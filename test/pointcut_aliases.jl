# Literal expectations intentionally do not use the implementation's name helpers.
@testset "Approved public macro and JoinPoint names" begin
    pointcuts = (
        ((:PointcutAssignment, :PCAssignment, :PCAssign), [:pattern]),
        ((:PointcutAssignmentArray, :PCAssignmentArray, :PCAssignArr), [:pattern]),
        ((:PointcutAssignmentStruct, :PCAssignmentStruct, :PCAssignStruct), [:pattern]),
        ((:PointcutCallFunction, :PCCallFunction, :PCCallFunc), [:pattern, 1]),
        ((:PointcutExecutionFunction, :PCExecutionFunction, :PCExecFunc), [:pattern, []]),
        ((:PointcutExecutionDoBlock, :PCExecutionDoBlock, :PCExecDoBlock), [[]]),
        ((:PointcutExecutionArrow, :PCExecutionArrow, :PCExecArrow), [[]]),
        (
            (
                :PointcutExecutionAnonymousFunction,
                :PCExecutionAnonymousFunction,
                :PCExecAnonFunc
            ),
            [[]]
        ),
        ((:PointcutModule, :PCModule), [:pattern, false]),
        ((:PointcutStruct, :PCStruct), [:pattern, false]),
        ((:PointcutReference, :PCReference, :PCRef), [:pattern]),
        ((:PointcutReferenceArray, :PCReferenceArray, :PCRefArr), [:pattern]),
        ((:PointcutReferenceStruct, :PCReferenceStruct, :PCRefStruct), [:pattern]),
        ((:PointcutUpdateAssignment, :PCUpdateAssignment, :PCUpdateAssign), [:pattern, :+]),
        ((:PointcutFor, :PCFor), [2]),
        ((:PointcutGenerator, :PCGenerator), [2]),
        ((:PointcutXPath, :PCXPath), ["//call"])
    )
    advices = (
        (:AdviceNothing, :ADNothing),
        (:AdviceBefore, :ADBefore),
        (:AdviceBeforeWithArgs, :ADBeforeWithArgs, :ADBeforeArgs),
        (:AdviceAfterReturning, :ADAfterReturning, :ADAfterReturn),
        (:AdviceAfterReturningWithArgs, :ADAfterReturningWithArgs, :ADAfterReturnArgs),
        (:AdviceAfterThrowing, :ADAfterThrowing, :ADAfterThrow),
        (:AdviceAfterThrowingWithArgs, :ADAfterThrowingWithArgs, :ADAfterThrowArgs),
        (:AdviceAfter, :ADAfter),
        (:AdviceAfterWithArgs, :ADAfterWithArgs, :ADAfterArgs),
        (:AdviceAfterCompletion, :ADAfterCompletion),
        (:AdviceRewrite, :ADRewrite),
        (:AdviceAppendFront, :ADAppendFront),
        (:AdviceAppendBack, :ADAppendBack),
        (:AdviceAround, :ADAround),
        (:AdviceAroundWithArgs, :ADAroundWithArgs, :ADAroundArgs)
    )
    # JoinPoint types are exported under their canonical names only.
    joinpoints = (
        (:JoinPointDefault,),
        (:JoinPointAssignment,),
        (:JoinPointAssignmentArray,),
        (:JoinPointAssignmentStruct,),
        (:JoinPointExecutionFunction,),
        (:JoinPointCallFunction,),
        (:JoinPointObject,),
        (:JoinPointModule,),
        (:JoinPointStruct,),
        (:JoinPointReferenceAssignment,),
        (:JoinPointReference,),
        (:JoinPointReferenceArray,),
        (:JoinPointReferenceStruct,)
    )
    expected_macros =
        Set(Symbol("@", name) for row in (first.(pointcuts)..., advices...) for name in row)
    forbidden_macros = Symbol.([
        "@PCMod",
        "@PCGen",
        "@PCUpAssign",
        "@PCAnonymousFunc",
        "@PCExecAnonymousFunc",
        "@PCExecAFunc",
        "@PUExecAFunc",
        "@PCAssignArray",
        "@PCAssignAry",
        "@PCAssignSt",
        "@PCMutAssignSt",
        "@PCRefArray",
        "@PCRefAry",
        "@PCRefSt",
        "@PCSt",
        "@ADAfterReturningArgs",
        "@ADAfterThrowingArgs",
        "@ADBeforeA",
        "@ADAfterA",
        "@ADAfterR",
        "@ADAfterRA",
        "@ADAfterReturningA",
        "@ADAfterThrowingA",
        "@ADAppendF",
        "@ADAppendB",
        "@ADAroundA",
        "@ADRuntimeAround",
        "@AdviceAfterRunning",
        "@ADAfterRun",
        "@PointcutExecFunc",
        "@AdviceBeforeArgs",
        "@PCUpdateAssignArr",
        "@PCExecAnonFunction"
    ])
    forbidden_jp = (
        :JPCallFunc,
        :JPCallFunction,
        :JPDefault,
        :JPAssignArray,
        :JPAssignAry,
        :JPAssignSt,
        :JPRefArray,
        :JPRefAry,
        :JPRefSt,
        :JPSt,
        :JoinPointAssignArr
    )
    for aliases in (first.(pointcuts)..., advices...)
        @test AspectWeaver.Weaving.shortname(first(aliases)) === aliases[2]
        @test AspectWeaver.Weaving.veryshortname(first(aliases)) === last(aliases)
    end
    for namespace in (AspectWeaver, AspectWeaver.Weaving)
        public = Set(names(namespace))
        actual_macros =
            Set(n for n in public if occursin(r"^@(Pointcut|PC|Advice|AD)", String(n)))
        @test actual_macros == expected_macros
        @test !any(n -> startswith(String(n), "JP"), public)
        # The exact public set above already excludes these from `names`.
        for name in (forbidden_macros..., forbidden_jp...)
            @test !isdefined(namespace, name)
        end
        for aliases in joinpoints, name in aliases
            @test name in public
            @test getfield(namespace, name) === getfield(AspectWeaver, first(aliases))
            @test getfield(namespace, name) isa Type
            @test !isdefined(namespace, Symbol("@", name))
        end
        caller = Module(gensym(:AliasCaller))
        Core.eval(
            caller,
            namespace === AspectWeaver ? :(using AspectWeaver) :
            :(using AspectWeaver.Weaving)
        )
        Core.eval(caller, :(calls = 0))
        Core.eval(caller, :(pattern = :caller_pattern))
        for (aliases, args) in pointcuts
            results = map(aliases) do name
                macroargs = [
                    :(
                        begin
                            global calls += 1
                            $(arg === :pattern ? :pattern : QuoteNode(arg))
                        end
                    ) for arg in args
                ]
                Core.eval(caller, :(calls = 0))
                value = Core.eval(
                    caller,
                    Expr(
                        :macrocall,
                        Symbol("@", name),
                        LineNumberNode(123, Symbol("foreign-alias.jl")),
                        macroargs...
                    )
                )
                @test Core.eval(caller, :calls) == length(args)
                @test value.file == "foreign-alias.jl"
                @test value.line == 123
                @test getfield(namespace, Symbol("@", name)) ===
                      getfield(AspectWeaver.Weaving, Symbol("@", name))
                value
            end
            @test all(pc -> typeof(pc) === typeof(first(results)), results)
            @test all(
                pc -> AspectWeaver.to_xpath(pc) == AspectWeaver.to_xpath(first(results)),
                results
            )
        end
        Core.eval(caller, :(generator = (args...) -> :(nothing)))
        advice_shape(value) = map(fieldnames(AspectWeaver.Advices)) do field
            selected = getfield(value, field)
            isnothing(selected) ? nothing :
            (
                typeof(selected),
                hasproperty(selected, :layout) ? selected.layout : nothing,
                selected.generator
            )
        end
        for aliases in advices
            results = Any[]
            for name in aliases
                Core.eval(caller, :(calls = 0))
                args =
                    first(aliases) === :AdviceNothing ? Any[] :
                    Any[:(
                        begin
                            global calls += 1
                            generator
                        end
                    )]
                value = Core.eval(
                    caller,
                    Expr(
                        :macrocall,
                        Symbol("@", name),
                        LineNumberNode(431, :advice_alias_source),
                        args...
                    )
                )
                @test value isa AspectWeaver.Advices
                @test Core.eval(caller, :calls) == length(args)
                push!(results, advice_shape(value))
            end
            @test all(==(first(results)), results)
        end
    end
    @test JoinPointAssignmentArray === JoinPointAssignmentStruct === JoinPointAssignment
    @test JoinPointModule === JoinPointStruct === JoinPointObject
    @test JoinPointReferenceArray === JoinPointReferenceStruct === JoinPointReference
end

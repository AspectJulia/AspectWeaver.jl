module TranslationValidation

using AspectWeaver

include("interpreter.jl")

operand_label(i) = i == 1 ? "operand" : "operand2"
cases() = [(arity, calls, failure) for arity in 1:2 for calls in 0:2 for
           failure in ["ok"; operand_label.(1:arity); ["body$i" for i in 1:calls]]]
const C11 = (1, 2, "ok")

function woven_case(arity, calls, failure)
    params = [:x, :y][1:arity]
    result = arity == 1 ? :x : :(x - y)
    for i in 1:calls
        if failure == "body$i"
            result = :(count(isequal("body"), events) == $i ? throw($failure) : $result)
        end
    end
    operands = map(1:arity) do i
        label = operand_label(i)
        value = failure == label ? :(throw($label)) : (i == 1 ? 3 : 5)
        :(begin
            push!(events, $label)
            $value
        end)
    end
    program = quote
        target($(params...)) = (push!(events, "body"); $result)
        target($(operands...))
    end
    around = calls == 0 ? :(p -> 12) : calls == 1 ? :(p -> p()) : :(p -> p() + p())
    aspect = Aspect(@PointcutCallFunction(:target), @AdviceAround(jp -> around))
    weave(
        program,
        [aspect];
        call_scope = :complete,
        config = AspConfig(preserve_linenumbernodes = true, debug_print_generated_syntax_tree = false)
    )
end

function default_lean_project()
    joinpath(dirname(@__DIR__), "lean")
end

function reference_rows(project, fuel)
    script = joinpath(@__DIR__, "ReferenceRows.lean")
    rows = Dict()
    cmd = Cmd(`lake env lean --run $script $fuel`; dir = abspath(project))
    for line in split(chomp(read(cmd, String)), '\n')
        fields = split(strip(line), '\t')
        arity, calls = parse.(Int, fields[1:2])
        key = (arity, calls, String(fields[3]))
        haskey(rows, key) && error("duplicate reference row $key")
        tag = Symbol(fields[4])
        if tag === :unknown && length(fields) == 5
            rows[key] = Unknown("Lean " * fields[5])
        else
            length(fields) == 6 && tag in (:val, :exn) || error("invalid reference row $line")
            value = tag === :val ? parse(Int, fields[5]) : String(fields[5])
            rows[key] = observation(tag, value, String.(split(fields[6], ',')))
        end
    end
    Set(keys(rows)) == Set(cases()) || error("incomplete reference case set")
    rows
end

function replay(ex)
    sandbox = Module(gensym(:Replay))
    events = String[]
    Core.eval(sandbox, :(events = $events))
    try
        observation(:val, Core.eval(sandbox, ex), events)
    catch err
        err isa String || rethrow()
        observation(:exn, err, events)
    end
end

function delay_operand(woven)
    mutant = deepcopy(woven)
    outer = only(x for x in mutant.args if Meta.isexpr(x, :call))
    capture = if Meta.isexpr(outer.args[end], :..., 1)
        name = splatname(outer.args[end])
        binding = only(x for x in mutant.args if Meta.isexpr(x, :(=), 2) && first(x.args) === name)
        tuple = last(binding.args)
        Meta.isexpr(tuple, :tuple, 1) || error("missing C11 operand tuple")
        tuple
    else
        outer
    end
    operand = capture.args[end]
    Meta.isexpr(operand, :block) || error("missing C11 operand capture")
    capture.args[end] = 3
    replacements = Ref(0)
    function visit(ex)
        ex isa Expr || return
        if Meta.isexpr(ex, :call, 4) && first(ex.args) === PROCEED
            closure = ex.args[2]
            Meta.isexpr(closure, :function, 2) || error("missing proceed continuation")
            call = closure.args[2]
            Meta.isexpr(call, :call, 3) && Meta.isexpr(call.args[end], :..., 1) ||
                error("missing forwarded positional arguments")
            call.args[end] = operand
            replacements[] += 1
        else
            foreach(visit, ex.args)
        end
    end
    visit(outer)
    replacements[] == 1 || error("expected one C11 continuation")
    mutant
end

function main(; project = default_lean_project(), fuel = 400, transform = identity,
              mutate = delay_operand)
    rows = reference_rows(project, fuel)
    passed = mismatches = unknowns = 0
    c11 = nothing
    for key in cases()
        expected = rows[key]
        ast = transform(woven_case(key...))
        key == C11 && (c11 = ast)
        actual = interpret(ast; fuel)
        if expected isa Unknown || actual isa Unknown
            reason = expected isa Unknown ? expected.reason : actual.reason
            println("UNKNOWN ", key, " ", reason)
            unknowns += 1
        elseif !same_observation(actual, expected)
            println("MISMATCH ", key, " ref=", expected, " AST=", actual)
            mismatches += 1
        else
            native = replay(ast)
            if same_observation(native, actual)
                passed += 1
            else
                println("MISMATCH ", key, " AST=", actual, " Julia=", native)
                mismatches += 1
            end
        end
    end
    println("normal pass=$passed mismatch=$mismatches unknown=$unknowns total=", length(rows))
    passed == length(rows) || return false

    expected = rows[C11]
    mutant = mutate(c11)
    actual = interpret(mutant; fuel)
    actual isa Unknown && (println("UNKNOWN C11 mutation ", actual.reason); return false)
    native = replay(mutant)
    duplicate = observation(:val, 6, ["operand", "body", "operand", "body"])
    detected = expected.evaluations === 1 && same_observation(actual, duplicate) &&
        same_observation(native, duplicate)
    println("C11 mutation detected=$detected ref=", expected, " AST=", actual, " Julia=", native)
    # Unsupported syntax must also be seen in an unreachable branch.
    unknown = interpret(Expr(:if, :(1 == 1), c11, Expr(:while, true, 0)))
    cutoff = interpret(c11; fuel = 0)
    controls = unknown isa Unknown && cutoff isa Unknown
    println("unknown controls passed=$controls (unsupported AST, exhausted interpreter fuel)")
    detected && controls
end

function cli(args)
    project = default_lean_project()
    fuel = 400
    while !isempty(args)
        option = popfirst!(args)
        if option == "--lean-project"
            project = popfirst!(args)
        elseif option == "--fuel"
            fuel = parse(Int, popfirst!(args))
        else
            error("unknown option $option")
        end
    end
    main(; project, fuel)
end

end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(TranslationValidation.cli(copy(ARGS)) ? 0 : 1)
end

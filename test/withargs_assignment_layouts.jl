@testset "Typed assignment native evaluation and caller bindings" begin
    init=quote
        events=Any[]
        mutable struct Box
            value
        end
        t(k, v) = (push!(events, k); v)
        a=zeros(Int, 2, 2)
        chain=[Box([0, 0])]
        box=Box(0)
        root() = (push!(events, :root); box)
        struct Indices end
        Base.length(::Indices) = 1
        Base.iterate(::Indices) = (push!(events, :iterate); (1, nothing))
        Base.iterate(::Indices, ::Nothing) = nothing
        positions() = (push!(events, :positions); Indices())
        struct Step end
        Base.:+(old::Tuple, ::Step) = (push!(events, (:old, old)); old .+ 1)
    end
    noop=@AdviceBeforeWithArgs :typed (jp->:((args...)->nothing))
    for (name, body) in (
        (:a, :(a[t(:i, 1), t(:j, 2)]=t(:rhs, 7))),
        (:a, :(a[begin, end]=t(:rhs, 7))),
        (:a, :(a[positions()..., t(:j, 2)]=t(:rhs, 7))),
        (:a, :(a[positions()..., end]+=t(:rhs, 7))),
        (:chain, :(chain[t(:i, 1)].value[t(:j, 2)]=t(:rhs, 7))),
        (:chain, :(chain[t(:i, 1)].value=t(:rhs, [7, 8]))),
        (:box, :(box.value=t(:rhs, 7))),
        (:box, :(box.value+=t(:rhs, 7))),
        (:x, quote
            x, y=t(:rhs, (2, 3))
            (x, y)
        end),
        (:z, quote
            x, (y, z)=t(:rhs, (1, (2, 3)))
            (x, y, z)
        end),
        (:box, quote
            (box.value, y)=t(:rhs, (4, 5))
            (box.value, y)
        end),
        # Element indices run after the RHS and after earlier elements are stored.
        (:a, quote
            i=1
            i, a[t(:i, i), t(:j, 2)]=t(:rhs, (2, 9))
            (i, a)
        end),
        (:a, quote
            (a[t(:i, 1), 1], chain[t(:k, 1)].value)=t(:rhs, (4, [5]))
            (a, chain[1].value)
        end),
        (:y, quote
            function update()
                x, y=1, 2
                r=((x, y)+=t(:rhs, Step()))
                (x, y, r)
            end
            update()
        end),
        (:x, quote
            function caller()
                x=1
                capture=()->x
                x=(x = 2; 3)
                (x, capture())
            end
            caller()
        end),
        (:a, quote
            function rebind()
                a=[Box(0)]
                other=[Box(0)]
                old=a
                a[t(:i, 1)].value=(a = other; t(:rhs, 9))
                (old[1].value, a[1].value)
            end
            rebind()
        end),
        (:x, quote
            x=t(:rhs, 7)
            x
        end)
    )
        result=compare_fixture(
            (; init, body = Expr(:block, body), observe = :(copy(events)));
            transform = ex->public_weave(ex, [Aspect(@PointcutAssignment(name), noop)])
        )
        @test result.transformed.exception===nothing
        @test result.transformed.input_unchanged
    end
    err=try
        public_weave(:((a[1], y)+=(1, 2)), [Aspect(@PointcutAssignment(:a), noop)])
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("destructuring update of plain variables", sprint(showerror, err))
end

@testset "Typed assignment refs, mixed mutation and shallow values" begin
    for update in (false, true)
        init=quote
            events=Any[]
            a=[2]
        end
        body=Expr(:block, update ? :(a[1]+=3) : :(a[1]=3))
        mutable=@AdviceBeforeWithArgs(
            :mutable,
            jp->:((args...)->begin
                push!(args[1], (type = :index, value = 99))
                push!(events, (:mutable, args))
            end)
        )
        typed=@AdviceBeforeWithArgs :typed (jp->:((args...)->push!(events, (:typed, args))))
        after=@AdviceAfterWithArgs :typed (jp->:((args...)->push!(events, (:after, args))))
        result=run_fixture(
            (; init, body, observe = :(copy(events)));
            transform = ex->public_weave(
                ex,
                [
                    Aspect(@PointcutAssignmentArray(:a), mutable),
                    Aspect(@PointcutAssignmentArray(:a), typed & after)
                ]
            )
        )
        @test result.exception===nothing
        @test result.value==(update ? 5 : 3)
        @test first.(result.observation)==[:mutable, :typed, :after]
        for e in result.observation[2:3]
            @test e[2][1]===((type = :index, value = 1),)
            @test e[2][2:end]==(update ? (3, :+) : (3,))
        end
    end
    fixture=(
        init = quote
            events=Any[]
            value=[1]
        end,
        body = Expr(:block, :(x=value)),
        observe = :((x===value, copy(value)))
    )
    advice=@AdviceBeforeWithArgs :typed (jp->:((refs, v)->(v[1]=2; push!(events, refs))))
    result=run_fixture(
        fixture;
        transform = ex->public_weave(ex, [Aspect(@PointcutAssignment(:x), advice)])
    )
    @test result.observation==(true, [2])
end

@testset "Assignment monitor resolution, failures and exception priority" begin
    for layout in (:mutable, :typed),
        update in (false, true),
        fail in
        (:none, :lhs, :rhs, :get, :op, :set, :before, :running, :throwing, :after, :both)
        # get/op are only reached by update assignment.
        !update && fail in (:get, :op) && continue
        fixture=(
            init = quote
                events=Any[]
                failat=$(QuoteNode(fail))
                problems=Dict(
                    k=>ErrorException(string(k)) for
                    k in (:lhs, :rhs, :get, :op, :set, :before, :running, :throwing, :after)
                )
                step(k) = begin
                    push!(events, k)
                    (
                        failat==k ||
                        (failat in (:throwing, :both) && k==:set) ||
                        (failat==:both && k in (:throwing, :after))
                    ) && throw(problems[k])
                end
                struct Number
                    v::Int
                end
                Base.:+(a::Number, b::Number) = (step(:op); Number(a.v+b.v))
                struct Target end
                Base.getindex(::Target, i) = (step(:get); Number(2))
                Base.setindex!(::Target, v, i) = (step(:set); v)
                target=Target()
                index() = (step(:lhs); 1)
                rhs() = (step(:rhs); Number(3))
            end,
            body = Expr(
                :block,
                update ? :(target[index()]+=rhs()) : :(target[index()]=rhs())
            ),
            observe = :(copy(events))
        )
        make(field, g) =
            AspectWeaver.Advices(; field=>AspectWeaver.Weaving.AdviceWithArgs(g, layout))
        before=make(:before, jp->:((args...)->step(:before)))
        running=make(:after_returning, jp->:((v, args...)->step(:running)))
        throwing=make(
            :after_throwing,
            jp->:((e, args...)->begin
                push!(events, (:throwing, e, args))
                step(:throwing)
            end)
        )
        after=make(:after, jp->:((args...)->begin
            push!(events, (:after, args))
            step(:after)
        end))
        result=run_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [
                    Aspect(
                        @PointcutAssignmentArray(:target),
                        before & running & throwing & after
                    )
                ]
            )
        )
        expected=fail==:both ? :after : fail
        @test result.exception===(
            fail==:none ? nothing :
            Core.eval(result.scope, :(problems[$(QuoteNode(expected))]))
        )
        records=filter(e->e isa Tuple, result.observation)
        @test first.(records)==(fail in (:none, :after) ? [:after] : [:throwing, :after])
        unresolved=fail in (:lhs, :rhs, :get)
        for e in records
            args=e[end]
            if unresolved
                @test args==ntuple(_->nothing, update ? 3 : 2)
            else
                @test args[1]==(
                    layout==:typed ? ((type = :index, value = 1),) :
                    [(type = :index, value = 1)]
                )
                @test args[2].v==3
            end
        end
        steps=filter(e->e isa Symbol, result.observation)
        @test count(==(:after), steps)==1
        @test count(==(:op), steps)<=(update ? 1 : 0)
        if fail==:none
            @test steps==(
                update ? [:lhs, :get, :rhs, :before, :op, :set, :running, :after] :
                [:rhs, :lhs, :before, :set, :running, :after]
            )
        end
    end
    for layout in (:mutable, :typed), transfer in (:return, :break), side in (:lhs, :rhs)
        escape=transfer==:return ? :(return 7) : :(break)
        operation=side==:lhs ? :(a[($escape)]=3) : :(a[1]=($escape))
        fixture=(
            init = :(events=Any[]),
            body = quote
                function caller()
                    a=[0]
                    for i = 1:2
                        $operation
                    end
                    a[1]
                end
                caller()
            end,
            observe = :(copy(events))
        )
        after=AspectWeaver.Advices(
            after = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:((args...)->push!(events, args)),
                layout
            )
        )
        result=run_fixture(
            fixture;
            transform = ex->public_weave(ex, [Aspect(@PointcutAssignmentArray(:a), after)])
        )
        @test result.exception===nothing
        @test result.value==(transfer==:return ? 7 : 0)
        @test result.observation[end]==(nothing, nothing)
    end
end

@testset "Assignment generators retain occurrence identity and order" begin
    for layout in (:mutable, :typed), fail in (false, true)
        generated=Symbol[]
        function insertion(kind, label)
            generator=jp->begin
                push!(generated, label)
                token=length(generated)
                :((args...)->push!(events, ($(QuoteNode(label)), $token)))
            end
            AspectWeaver.Advices(;
                kind=>AspectWeaver.Weaving.AdviceWithArgs(generator, layout)
            )
        end
        around=@AdviceRewrite((jp, ex)->begin
            push!(generated, :around)
            ex
        end)
        before=insertion(:before, :before)
        running=insertion(:after_returning, :running)
        throwing=insertion(:after_throwing, :throwing)
        after=insertion(:after, :after)
        fixture=(
            init = quote
                events=Any[]
                a=[0]
                rhs() = $(fail) ? error("rhs") : 3
            end,
            body = Expr(:block, :(a[1]=rhs())),
            observe = :(copy(events))
        )
        result=run_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [
                    Aspect(
                        @PointcutAssignmentArray(:a),
                        before & around & running & throwing & after
                    ),
                    Aspect(@PointcutAssignmentArray(:a), before & after)
                ]
            )
        )
        # Generators run from the highest layer; a Rewrite needs its inner layers first.
        @test generated==[:before, :running, :throwing, :after, :before, :after, :around]
        # A failing right-hand side precedes every layer, so exit advice runs inner first.
        @test result.observation==(
            fail ? [(:after, 6), (:throwing, 3), (:after, 4)] :
            [(:before, 1), (:before, 5), (:after, 6), (:running, 2), (:after, 4)]
        )
    end
end

@testset "Zero-index assignment targets" begin
    W=AspectWeaver.Weaving
    for (ex, assignments, updates) in (
            (:(r[]=1), 1, 0),
            (:(r[]+=1), 1, 1),
            (:(r[1]=1), 1, 0),
            (:(x=r[]), 0, 0),
            (:(r[]=r[]), 1, 0)
        ),
        (pc, count) in (
            PC(:assignment_array; pattern = :r)=>assignments,
            PC(:assignment; pattern = :r)=>assignments,
            PC(:update_assignment; pattern = :r)=>updates
        )

        @test length(select_joinpoints(ex, pc).occurrences)==count
        st=Expr(:toplevel, ex)
        plan=W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        xml=W.structure_index(st; plan = nothing)
        walk=W.structure_index(st; plan)
        @test isnothing(walk.doc)
        @test first.(W.selected_occurrences(walk, pc))==first.(
            W.selected_occurrences(xml, pc)
        )
    end
    # `r[]` and `T[]` share syntax, so a zero-index read stays unselected.
    @test isempty(select_joinpoints(:(x=r[]), PC(:reference; pattern = :r)).occurrences)

    for layout in (:typed, :mutable),
        update in (false, true),
        init_value in (:(Ref(2)), :(fill(2)))

        fixture=(
            init = quote
                events=Any[]
                advised=Any[]
                r=$init_value
                t(k, v) = (push!(events, k); v)
            end,
            body = Expr(:block, update ? :(r[]+=t(:rhs, 3)) : :(r[]=t(:rhs, 3)), :(r[])),
            observe = :(copy(events))
        )
        make(field, g) =
            AspectWeaver.Advices(; field=>AspectWeaver.Weaving.AdviceWithArgs(g, layout))
        before=make(:before, jp->:((args...)->push!(advised, (:before, args))))
        after=make(:after, jp->:((args...)->push!(advised, (:after, args))))
        throwing=make(
            :after_throwing,
            jp->:((e, args...)->push!(advised, (:throwing, args)))
        )
        advices=before & after & throwing
        result=compare_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [Aspect(@PointcutAssignmentArray(:r), advices)]
            )
        )
        @test result.transformed.exception===nothing
        @test result.transformed.value==(update ? 5 : 3)
        advised=Core.eval(result.transformed.scope, :advised)
        @test first.(advised)==[:before, :after]
        for (_, args) in advised
            @test args[1]==(
                layout==:typed ? ((type = :index, value = ()),) :
                [(type = :index, value = ())]
            )
            @test args[2:end]==(update ? (3, :+) : (3,))
        end
    end

    for layout in (:mutable, :typed),
        update in (false, true),
        fail in (:none, :rhs, :get, :op, :set, :before, :after)

        !update && fail in (:get, :op) && continue
        fixture=(
            init = quote
                events=Any[]
                failat=$(QuoteNode(fail))
                problems=Dict(
                    k=>ErrorException(string(k)) for
                    k in (:rhs, :get, :op, :set, :before, :after)
                )
                step(k) = (push!(events, k); failat==k && throw(problems[k]))
                struct Number
                    v::Int
                end
                Base.:+(a::Number, b::Number) = (step(:op); Number(a.v+b.v))
                struct Target end
                Base.getindex(::Target) = (step(:get); Number(2))
                Base.setindex!(::Target, v) = (step(:set); v)
                target=Target()
                rhs() = (step(:rhs); Number(3))
            end,
            body = Expr(:block, update ? :(target[]+=rhs()) : :(target[]=rhs())),
            observe = :(copy(events))
        )
        native=run_fixture(fixture)
        make(field, g) =
            AspectWeaver.Advices(; field=>AspectWeaver.Weaving.AdviceWithArgs(g, layout))
        before=make(:before, jp->:((args...)->step(:before)))
        throwing=make(
            :after_throwing,
            jp->:((e, args...)->push!(events, (:throwing, e, args)))
        )
        after=make(:after, jp->:((args...)->begin
            push!(events, (:after, args))
            step(:after)
        end))
        result=run_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [Aspect(@PointcutAssignmentArray(:target), before & throwing & after)]
            )
        )
        @test result.exception===(
            fail==:none ? nothing :
            Core.eval(result.scope, :(problems[$(QuoteNode(fail))]))
        )
        steps=filter(e->e isa Symbol && e!=:before && e!=:after, result.observation)
        # A failing Before advice stops the operation before the native steps finish.
        fail==:before || @test steps==filter(e->e!=:before && e!=:after, native.observation)
        records=filter(e->e isa Tuple, result.observation)
        @test first.(records)==(fail in (:none, :after) ? [:after] : [:throwing, :after])
        for e in records
            args=e[end]
            if fail in (:rhs, :get)
                @test args==ntuple(_->nothing, update ? 3 : 2)
            else
                @test args[1]==(
                    layout==:typed ? ((type = :index, value = ()),) :
                    [(type = :index, value = ())]
                )
                @test args[2].v==3
            end
        end
        if fail==:none
            @test filter(e->e isa Symbol, result.observation)==(
                update ? [:get, :rhs, :before, :op, :set, :after] :
                [:rhs, :before, :set, :after]
            )
        end
    end
end

@testset "Top-level WithArgs assignments keep per-evaluation temporaries" begin
    for (source, pc, nested_expected) in (
        (:(x = target()), PC(:assignment; pattern = :x), 2),
        (:((x, y) = (target(), 0)), PC(:assignment; pattern = :x), 2)
    )
        owner = Module(gensym(:AssignmentReentry))
        Core.eval(
            owner,
            quote
                count = Ref(0)
                nested = Ref(false)
                output = Ref{Any}()
                nested_results = Any[]
                target() = (count[] += 1)
                function callback()
                    if !nested[]
                        nested[] = true
                        push!(nested_results, Core.eval(@__MODULE__, output[]))
                    end
                    nothing
                end
            end
        )
        aspect =
            Aspect(pc, @AdviceBeforeWithArgs(:typed, _ -> :((refs, value) -> callback())))
        output = weave(source, [aspect]; call_scope = :complete)
        Base.invokelatest(getfield, owner, :output)[] = output
        result = Core.eval(owner, output)
        @test Base.invokelatest(getfield, owner, :x) == 1
        @test result isa Int || result isa Tuple
        @test length(Base.invokelatest(getfield, owner, :nested_results)) == 1
    end
    lifetime_sources = (
        (quote
            x = target()
            x = nothing
            nothing
        end, PC(:assignment; pattern = :x)),
        (quote
            x = [0]
            x[1] += target()[1]
            nothing
        end, PC(:update_assignment; pattern = :x)),
        (quote
            a = [0]
            a[1] = target()[1]
            nothing
        end, PC(:assignment_array; pattern = :a))
    )
    for (source, pc) in lifetime_sources
        aspect = Aspect(pc, @AdviceBeforeWithArgs(:typed, _ -> :((args...) -> nothing)))
        scope = Module(gensym(:AssignmentLifetime))
        Core.eval(scope, quote
            references = WeakRef[]
            function target()
                value = zeros(UInt8, 4096)
                push!(references, WeakRef(value))
                value
            end
        end)
        for _ = 1:3
            @test Core.eval(scope, weave(deepcopy(source), [aspect])) === nothing
        end
        GC.gc(true)
        GC.gc(true)
        @test all(
            ref -> ref.value === nothing,
            Base.invokelatest(getfield, scope, :references)
        )
    end
end

@testset "Top-level exit Advice arguments are per invocation" begin
    pc = PC(:assignment; pattern = :x)
    with_args(kind, layout) = AspectWeaver.Advices(;
        kind =>
            AspectWeaver.Weaving.AdviceWithArgs(_ -> :((args...) -> nothing), layout)
    )
    source = quote
        x = target()
        x = nothing
        nothing
    end
    for kind in (:after, :after_throwing), layout in (:typed, :mutable)
        owner = Module(gensym(:ExitArgumentLifetime))
        Core.eval(owner, quote
            references = WeakRef[]
            function target()
                value = zeros(UInt8, 4096)
                push!(references, WeakRef(value))
                value
            end
        end)
        # A binding added by evaluation is visible only from the latest world.
        bindings() = Set(Base.invokelatest(names, owner; all = true))
        before = bindings()
        for _ = 1:3
            woven = weave(deepcopy(source), [Aspect(pc, with_args(kind, layout))])
            @test Core.eval(owner, woven) === nothing
        end
        @test all(setdiff(bindings(), before)) do name
            name === :x && return true
            binding = Base.invokelatest(getfield, owner, name)
            binding isa DataType && binding <: Function
        end
        GC.gc(true)
        GC.gc(true)
        references = Base.invokelatest(getfield, owner, :references)
        @test length(references) == 3
        @test all(ref -> ref.value === nothing, references)
    end

    owner = Module(gensym(:ExitArgumentReentry))
    Core.eval(owner, quote
        count = Ref(0)
        nested = Ref(false)
        output = Ref{Any}()
        exits = Int[]
        target() = (count[] += 1)
        function reenter()
            if !nested[]
                nested[] = true
                Core.eval(@__MODULE__, output[])
            end
            nothing
        end
    end)
    advice = AspectWeaver.Advices(
        before = AspectWeaver.Weaving.AdviceWithArgs(
            _ -> :((refs, value) -> reenter()),
            :typed
        ),
        after = AspectWeaver.Weaving.AdviceWithArgs(
            _ -> :((refs, value) -> push!(exits, value)),
            :typed
        )
    )
    output = weave(:(x = target()), [Aspect(pc, advice)]; call_scope = :complete)
    Base.invokelatest(getfield, owner, :output)[] = output
    @test Core.eval(owner, output) == 1
    @test Base.invokelatest(getfield, owner, :x) == 1
    # The outer exit Advice reads its own arguments after the nested evaluation.
    @test Base.invokelatest(getfield, owner, :exits) == [2, 1]
end

@testset "Typed variable assignments keep their native evaluation boundary" begin
    quiet(layout) =
        layout == :typed ?
        Aspect(
            PC(:assignment; pattern = :x),
            @AdviceBeforeWithArgs(:typed, _ -> :((refs, value) -> nothing))
        ) :
        Aspect(
            PC(:assignment; pattern = :x),
            @AdviceAfterWithArgs(_ -> :((refs, value) -> nothing))
        )
    function run_global(source; fail_type = false, woven = nothing, prepared = false)
        owner = Module(gensym(:TypeOrder))
        Core.eval(owner, quote
            events = Symbol[]
            function choose_type()
                push!(events, :type)
                $fail_type && error("type failed")
                Int
            end
            rhs() = (push!(events, :rhs); 7)
        end)
        output =
            isnothing(woven) ? deepcopy(source) :
            prepared ?
            preview_weave(prepare_inspection_context(deepcopy(source)), [woven]).after :
            weave(deepcopy(source), [woven])
        value = try
            Core.eval(owner, output)
        catch err
            typeof(err)
        end
        (; value, events = copy(Base.invokelatest(getfield, owner, :events)))
    end
    sources = (:(x::choose_type() = rhs()), quote
        if true
            x::choose_type() = rhs()
        end
    end)
    for layout in (:typed, :mutable), source in sources, fail_type in (false, true)
        native = run_global(source; fail_type)
        woven = run_global(source; fail_type, woven = quiet(layout))
        @test native.value == woven.value
        @test native.events == woven.events
    end
    # The binding's declared type still applies to the assigned value.
    declared = Module(gensym(:GlobalDeclaration))
    Core.eval(declared, :(x::Int = 1))
    Core.eval(declared, weave(:(x::Int = 2.0), [quiet(:typed)]))
    @test Base.invokelatest(getfield, declared, :x) === 2
    # Inspection results show the plain assignment, while a preview of a prepared
    # context still evaluates the type first.
    typed = Expr(:toplevel, :(x::Int = 1))
    plain(input) = Meta.isexpr(only(input.args), :(=), 2)
    selector = PC(:assignment; pattern = :x)
    context = prepare_inspection_context(deepcopy(typed))
    @test plain(context.selection_input)
    @test plain(select_joinpoints(deepcopy(typed), selector).selection_input)
    @test plain(select_joinpoints(context, selector).selection_input)
    @test plain(preview_weave(deepcopy(typed), [quiet(:typed)]).selection_input)
    @test plain(preview_weave(context, [quiet(:typed)]).selection_input)
    let source = sources[1]
        native = run_global(source)
        previewed = run_global(source; woven = quiet(:typed), prepared = true)
        @test native.value == previewed.value
        @test native.events == previewed.events
    end
    # Locals evaluate the RHS before their type, whatever form the RHS has.
    locals = (
        quote
            function work()
                y = 1
                x::(y = 2; Int) = y
                (x, y)
            end
            work()
        end,
        quote
            function work()
                events = Symbol[]
                t() = (push!(events, :type); Int)
                r() = (push!(events, :rhs); 1)
                x::t() = r()
                events
            end
            work()
        end,
        quote
            function work()
                x::Int = 1
                x = 2.0
                x
            end
            work()
        end,
        quote
            let
                x::Int = 4.0
                x
            end
        end
    )
    for layout in (:typed, :mutable), source in locals
        native = Core.eval(Module(gensym(:NativeLocal)), deepcopy(source))
        woven = Core.eval(
            Module(gensym(:WovenLocal)),
            weave(deepcopy(source), [quiet(layout)]; call_scope = :complete)
        )
        @test woven == native
    end
end

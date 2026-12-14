# The explicit state models whose protocols formal/tla checks.

@testset "Registration slot states and publication" begin
    W = AspectWeaver.Weaving
    scope = Module(gensym(:SlotStates))
    @test W.registration_slot(scope) == (W.SlotAbsent, nothing)
    setupasp(Aspect[]; scope)
    state, slot = W.registration_slot(scope)
    @test state === W.SlotPublished
    first_owner = slot[]
    setupasp(Aspect[]; scope)
    # Re-registration keeps the Ref and replaces its owner.
    @test W.registration_slot(scope)[2] === slot
    @test slot[] !== first_owner

    foreign = Module(gensym(:SlotForeign))
    Core.eval(foreign, :(const $(W.registered_weaver_slot) = 1))
    @test W.registration_slot(foreign) == (W.SlotForeign, nothing)
    @test_throws ArgumentError W.publish_registration!(foreign, first_owner)
    @test_throws ArgumentError setupasp(Aspect[]; scope = foreign)
end

@testset "include_weaved moves from prefix to active once" begin
    W = AspectWeaver.Weaving
    mktempdir() do dir
        path = joinpath(dir, "phases.jl")
        write(path, "before = 1\nAspectWeaver.@useasp\nafter = before + 1\n")
        scope = Module(gensym(:UseaspPhases))
        Core.eval(scope, :(using AspectWeaver))
        setupasp(Aspect[]; scope)
        load = W.UseaspLoad(scope, W.useasp_source_index(path), identity, :fragment)
        @test load.phase === W.UseaspPrefix && isnothing(load.owner)
        phases = W.UseaspPhase[]
        Base.include(scope, path) do ex
            value = W.useasp_load!(load, ex)
            push!(phases, load.phase)
            value
        end
        @test phases == [W.UseaspPrefix, W.UseaspActive, W.UseaspActive]
        @test load.position == 3 && isempty(load.prefix)
        @test load.owner === W.registration_slot(scope)[2][]
        @test isnothing(W.useasp_finish(load))
        @test Base.invokelatest(getfield, scope, :after) == 2
    end
end

@testset "Task-local save and restore keep presence and value" begin
    W = AspectWeaver.Weaving
    key = :AspectWeaver_state_model_key
    storage = task_local_storage()
    for (present, value) in ((false, nothing), (true, nothing), (true, :kept))
        present ? (storage[key] = value) : delete!(storage, key)
        outer = W.task_local_save(key)
        storage[key] = :outer
        inner = W.task_local_save(key)
        storage[key] = :inner
        W.task_local_restore!(inner)
        @test storage[key] === :outer
        W.task_local_restore!(outer)
        @test haskey(storage, key) == present
        present && @test storage[key] === value
    end
    delete!(storage, key)
end

@testset "World-stamped cache recomputes in a new world or after a reset" begin
    W = AspectWeaver.Weaving
    @test W.GENERIC_DEEPCOPY isa W.WorldStampedCache{DataType, Bool}
    cache = W.WorldStampedCache{Symbol, Int}()
    @test cache.stamp == W.NO_WORLD
    calls = Ref(0)
    compute = () -> (calls[] += 1)
    @test W.world_cached!(compute, cache, :a) == 1
    @test W.world_cached!(compute, cache, :a) == 1
    @test cache.stamp == Base.get_world_counter()
    W.reset_world!(cache)
    @test W.world_cached!(compute, cache, :a) == 2
    Core.eval(Module(gensym(:WorldProbe)), :(probe() = 1))
    @test W.world_cached!(compute, cache, :a) == 3
end

@testset "A weave records each failure once" begin
    W = AspectWeaver.Weaving
    context = W.DiagnosticContext(W.WeaveDiagnostic[], false, false, nothing)
    err = ErrorException("failed")
    @test !W.recorded_last(context, err)
    W.record_issue!(context, :invalid_input, err)
    @test W.recorded_last(context, err)
    @test !W.recorded_last(context, ErrorException("another failure"))
    # A thrown `nothing` is distinguished from no record.
    @test !W.recorded_last(context, nothing)
    W.record_issue!(context, :internal_error, nothing)
    @test W.recorded_last(context, nothing)
end

@testset "Preview stages advance and plan statuses follow their table" begin
    T = AspectWeaver.Tools
    @test T.PREVIEW_STAGES == (:input, :preprocess, :introduction, :selection, :weave)
    @test T.advance_stage(:preprocess, :introduction) === :introduction
    @test T.advance_stage(:introduction, :weave) === :weave
    @test_throws ArgumentError T.advance_stage(:selection, :introduction)
    @test_throws ArgumentError T.advance_stage(:weave, :weave)

    @test T.plan_transition(:planned, :generated) === :skipped_generated
    @test T.plan_transition(:planned, :unsupported) === :skipped_unsupported
    @test T.plan_transition(:applied, :generated) === :rejected
    @test isnothing(T.plan_transition(:applied, :unsupported))
    for status in (:skipped_inactive, :skipped_unsupported, :skipped_generated, :rejected),
        event in (:generated, :unsupported)

        @test isnothing(T.plan_transition(status, event))
    end
end

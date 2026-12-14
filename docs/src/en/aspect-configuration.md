# Inspecting and changing the configuration

[日本語](../ja/aspect-configuration.md)

`inspect_aspects` creates a snapshot (`AspectConfiguration`) that holds a list of Aspects together with the configuration, precedence and Introductions. A snapshot can be passed to `weave`, `preview_weave`, `@weave` and `setupasp` in place of a list of Aspects. This page explains how to create, filter, reorder and reconfigure a snapshot.

This example creates a configuration snapshot from an Aspect list, removes an unneeded Aspect and changes the order. The registered configuration is not changed until `setupasp` is called.

```julia
using AspectWeaver

pc = PC(:call_function; pattern=:identity)
aspects = [Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)); name=name)
    for name in (:trace, :metrics, :noise)]
snapshot = inspect_aspects(aspects;
    config=AspConfig(toolsetname_header=:debug), sym_prefix=:example)

kept = filter_aspects(snapshot) do aspect
    aspect.name != :noise
end
reordered = reorder_aspects(kept, [2, 1])
@assert [aspect.name for aspect in reordered.aspects] == [:metrics, :trace]
@assert reordered.registration_indices == [2, 1]
@assert length(snapshot.aspects) == 3
println((names=[aspect.name for aspect in reordered.aspects],
    registration_indices=reordered.registration_indices, order=reordered.order))

input = :(identity(1))
trial = preview_weave(input, reordered)
output = weave(input, reordered)
@assert output isa Expr
@assert trial.summary.selected_count == 2
println(trial.summary)

scope = Module(gensym(:InspectionExample))
setupasp(reordered; scope=scope)
active = inspect_aspects(scope)
@assert [aspect.name for aspect in active.aspects] == [:metrics, :trace]
@assert active.config.toolsetname_header == :debug
```

```text
(names = [:metrics, :trace], registration_indices = [2, 1], order = [1, 2])
(selected_count = 2, applied_count = 2, issue_count = 0, kinds = Dict(:matched => 2))
```

`inspect_aspects(aspects; config, sym_prefix, precedence, introductions)` returns an `AspectConfiguration`. `inspect_aspects(scope::Module)` reads the current configuration last registered in that Module. It also works with a custom `toolsetname_header`, and raises `ArgumentError` if nothing is registered.

A snapshot has `aspects`, `config`, `sym_prefix`, `precedence`, `introductions`, `order` (the effective application order) and `registration_indices`, which tracks indices in the original list. `filter_aspects(predicate, snapshot)` and `reorder_aspects(snapshot, permutation)` return a new, validated snapshot. A reordering must specify each index of the current list exactly once. If there are precedence constraints by name, those constraints determine the effective order.

If a filter removes a name referenced by precedence, specify explicitly a `precedence` that holds with only the remaining Aspects. To remove the constraints as well, write `filter_aspects(predicate, snapshot; precedence=Pair{Symbol,Symbol}[])`. Reordering can also replace `precedence`. The validation rules for names, cycles and constraints are the same as in [Aspect precedence](advices.md#Aspect-precedence).

`filter_aspects(predicate, snapshot; precedence=:project)` carries precedence that goes through removed Aspects over to the remaining Aspects. For each path in the original precedence graph that starts at a remaining Aspect and passes only through removed Aspects to the next remaining Aspect, a constraint between those two is created. Removing `:middle` from `:high => :middle, :middle => :low` gives `:high => :low`. A path stops when it reaches a remaining Aspect, and identical constraints are merged into one. Original constraints between remaining Aspects are kept as they are. Original constraints that involve a removed Aspect are used only as parts of paths and are not kept themselves. What is kept is the precedence relation between the remaining Aspects; the result is not necessarily the original `order` with the removed Aspects taken out. Aspects with no path between them are ordered as usual, by the earliest registration position among the eligible ones. The created constraints are stored in the snapshot's `precedence` and are used by later `reconfigure` and `setupasp` calls. Only `filter_aspects` accepts `:project`; `reconfigure` and `reorder_aspects` raise `ArgumentError` for it.

```julia
using AspectWeaver

pc = PC(:call_function; pattern=:identity)
aspects = [Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)); name=name)
    for name in (:low, :middle, :high)]
snapshot = inspect_aspects(aspects; precedence=[:high => :middle, :middle => :low])
kept = filter_aspects(a -> a.name != :middle, snapshot; precedence=:project)
@assert kept.precedence == [:high => :low]
@assert [kept.aspects[i].name for i in kept.order] == [:high, :low]
```

`reconfigure(snapshot; config, sym_prefix, precedence, introductions)` returns a new snapshot in which only the given settings are replaced. Settings that are not given keep the values of the original snapshot. The Aspect list and `registration_indices` are carried over unchanged, so after filtering or reordering, changing the settings keeps the preview `registration_index` at the index in the original list. The settings are validated by the same rules as `inspect_aspects`, and an invalid `config`, precedence or Introduction raises `ArgumentError`. This function cannot change the Aspect list, and other keywords such as `aspects` raise `ArgumentError`. Change the list with `filter_aspects` and `reorder_aspects`. The original snapshot is not changed.

```julia
using AspectWeaver

pc = PC(:call_function; pattern=:identity)
aspects = [Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)); name=name)
    for name in (:trace, :metrics, :noise)]
snapshot = inspect_aspects(aspects; config=AspConfig(toolsetname_header=:debug))
kept = reorder_aspects(filter_aspects(a -> a.name != :noise, snapshot), [2, 1])
changed = reconfigure(kept; config=AspConfig(toolsetname_header=:release))
@assert changed.registration_indices == [2, 1]
@assert changed.config.toolsetname_header == :release
@assert kept.config.toolsetname_header == :debug
```

`setupasp(snapshot; scope)` accepts nothing but `scope`. To change the settings to register, first create a new snapshot with `reconfigure`.

These snapshots are shallow copies: only arrays such as the Aspect list and the order are held separately, and references to Aspects, Pointcuts, Introductions, functions, Modules and so on are shared.

`weave(input, snapshot)` and `preview_weave(input, snapshot)` use each setting of the snapshot. `setupasp(snapshot; scope=...)` applies a copy of the configuration through the ordinary registration process. For usage after registration, see [Top-level weaving](weave.md).

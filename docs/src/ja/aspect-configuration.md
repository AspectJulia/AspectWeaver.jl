# 設定の確認と変更

[English](../en/aspect-configuration.md)

`inspect_aspects` は、Aspectの列と設定・優先順位・Introductionをまとめたsnapshot（`AspectConfiguration`）を作る。snapshotは `weave`、`preview_weave`、`@weave`、`setupasp` にAspectの列の代わりに渡せる。このページでは、snapshotの作成、絞り込み、並べ替え、再設定を説明する。

Aspect列から設定のsnapshotを作り、不要なAspectを除いて順序を変える例。`setupasp` を呼ぶまでは、登録済みの設定を変更しない。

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

`inspect_aspects(aspects; config, sym_prefix, precedence, introductions)` は `AspectConfiguration` を返す。`inspect_aspects(scope::Module)` は、そのModuleで最後に登録した現在の設定を読む。独自の `toolsetname_header` でも利用でき、登録がなければ `ArgumentError` となる。

snapshotには `aspects`、`config`、`sym_prefix`、`precedence`、`introductions`、有効な適用順の `order`、元の列の番号を追跡する `registration_indices` がある。`filter_aspects(predicate, snapshot)` と `reorder_aspects(snapshot, permutation)` は、検証済みの新しいsnapshotを返す。並べ替えには現在の列の各番号をちょうど1回ずつ指定する。名前による優先順位制約がある場合は、その制約が有効な順序を決める。

優先順位で参照する名前をfilterで除く場合は、残るAspectだけで成立する `precedence` を明示する。制約も除く場合は `filter_aspects(predicate, snapshot; precedence=Pair{Symbol,Symbol}[])` と書く。並べ替えでも `precedence` を置き換えられる。名前・循環・制約の検証規則は[Aspectの優先順位](advices.md#Aspectの優先順位)と同じ。

`filter_aspects(predicate, snapshot; precedence=:project)` は、除いたAspectを経由する優先を残るAspectの間に移す。元の優先のグラフで、残るAspectから除くAspectだけを通って次の残るAspectに着く経路ごとに、その2つの間の制約を作る。`:high => :middle, :middle => :low` から `:middle` を除くと `:high => :low` になる。残るAspectに着いた経路はそこで止め、同じ制約は1つにまとめる。残るAspect同士の元の制約はそのまま残る。除いたAspectを含む元の制約は経路の一部としてだけ使い、そのままは残さない。保つのは残るAspectの間の優先の関係であり、元の `order` から除いたAspectを取り除いた順と同じとは限らない。経路のないAspect同士は、通常どおり選べるものの中で登録の位置が早い順に並ぶ。作った制約はsnapshotの `precedence` に入り、後の `reconfigure` や `setupasp` もこれを使う。`:project` は `filter_aspects` だけが受け付け、`reconfigure` と `reorder_aspects` では `ArgumentError` となる。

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

`reconfigure(snapshot; config, sym_prefix, precedence, introductions)` は、指定した設定だけを置き換えた新しいsnapshotを返す。指定しない設定は元のsnapshotの値を使う。Aspectの列と `registration_indices` はそのまま引き継ぐため、filterや並べ替えの後に設定を変えても、previewの `registration_index` は元の列の番号のままとなる。設定は `inspect_aspects` と同じ規則で検証し、不正な `config`・優先順位・Introductionは `ArgumentError` となる。Aspectの列はこの関数では変えられず、`aspects` 等の他のキーワードは `ArgumentError` となる。列は `filter_aspects` と `reorder_aspects` で変える。元のsnapshotは変わらない。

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

`setupasp(snapshot; scope)` は `scope` 以外の指定を受け付けない。登録する設定を変える場合は、先に `reconfigure` で新しいsnapshotを作る。

これらのsnapshotは浅いコピーである。Aspect列や順序等の配列だけを別に保持し、Aspect・Pointcut・Introductionや関数、Module等への参照は共有する。

`weave(input, snapshot)` と `preview_weave(input, snapshot)` はsnapshotの各設定を使う。`setupasp(snapshot; scope=...)` は通常の登録処理を通して設定のコピーを適用する。登録後の使い方は[トップレベルの織込み](weave.md)を参照。

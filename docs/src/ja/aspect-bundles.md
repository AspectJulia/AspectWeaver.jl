# PointcutとAspectをmoduleで再利用する

[English](../en/aspect-bundles.md)

`AspectBundle` は、名前付きのPointcutとAspect、および順序付きのIntroductionを通常のJulia moduleから提供するための値である。利用先で必要な定義を選び、登録せずに織り込むか、利用先のmoduleへ明示的に登録する。提供元での `setupasp` は不要である。

各コードブロックは、それぞれ新しいJuliaセッションで単独実行できる。

## 提供元のmoduleとfactory

引数で変える設定は、次の `make_bundle` のように通常のJulia関数で受け取る。固定の選択条件だけを提供する場合は、`selectors` のような定数も使える。

```julia
module TraceTools
using AspectWeaver

const calls = PC(:call_function; pattern=:identity)
const selectors = AspectBundle(@__MODULE__; pointcuts=(calls=calls,))
record!(sink, value) = push!(sink, value)

function make_bundle(sink; tag=:trace)
    helper = GlobalRef(@__MODULE__, :record!)
    before = @AdviceBeforeWithArgs(:typed, jp ->
        :((refs, info) -> $helper($sink, ($(QuoteNode(tag)), info.args[1]))))
    AspectBundle(@__MODULE__; pointcuts=(calls=calls,),
        aspects=(trace=Aspect(calls, before),))
end
end
```

`pointcuts` と `aspects` はNamedTupleで指定する。`bundle.pointcuts.calls` や `bundle.aspects.trace` で各値を取り出せる。Pointcutを複数のAspectから共有することもできる。コンストラクターはgeneratorを実行せず、moduleへの登録も行わない。

別ファイルなら、提供元を `include("TraceTools.jl")` してから利用先を読み込む。パッケージとして配布する場合は、通常のJuliaパッケージとして依存を用意し、`using TraceTools` などで読み込む。`AspectBundle` 自体にはファイルやパッケージを読み込む機能はない。

## 別のmoduleで選んで実行する

利用先では、名前付きのAspectを選んで設定snapshotにできる。`preview_weave` はgeneratorを実行して生成コードを調べるが、生成したコールバックは実行しない。次の例では、その後の `@weave` が利用先のトップレベルでコードを実行する。

```julia
module TraceTools
using AspectWeaver

const calls = PC(:call_function; pattern=:identity)
const selectors = AspectBundle(@__MODULE__; pointcuts=(calls=calls,))
record!(sink, value) = push!(sink, value)

function make_bundle(sink; tag=:trace)
    helper = GlobalRef(@__MODULE__, :record!)
    before = @AdviceBeforeWithArgs(:typed, jp ->
        :((refs, info) -> $helper($sink, ($(QuoteNode(tag)), info.args[1]))))
    AspectBundle(@__MODULE__; pointcuts=(calls=calls,),
        aspects=(trace=Aspect(calls, before),))
end
end

module Client
using AspectWeaver
using ..TraceTools

const events = Any[]
const bundle = TraceTools.make_bundle(events; tag=:client)
const selected = inspect_aspects([bundle.aspects.trace])
const preview = preview_weave(:(identity(7)), selected)
@assert isempty(events)
println(preview.summary)

@weave selected begin
    result = identity(7)
end
@assert result == 7
@assert events == Any[(:client, 7)]
end
```

```text
(selected_count = 1, applied_count = 1, issue_count = 0, kinds = Dict(:matched => 1))
```

全Aspectを使う場合は、`weave(expr, bundle)`、`preview_weave(expr, bundle)`、`@weave bundle begin ... end` にbundleを直接渡せる。準備済みの[`InspectionContext`](inspection.md#準備済み入力を再利用する)には `preview_weave(context, bundle)` で渡せる。上の例の `inspect_aspects` が返す値をsnapshotと呼ぶ。snapshotはAspectの列と設定・優先順位・Introductionをまとめた値（`AspectConfiguration`）で、`weave`、`preview_weave`、`@weave`、`setupasp` にAspectの列の代わりに渡せる。snapshotの絞り込みや並べ替えは[設定の確認と変更](aspect-configuration.md#設定の確認と変更)を参照する。

## Pointcutだけを再利用する

提供元のAdviceを使わず、共有のPointcutに利用先独自のAdviceを組み合わせられる。次の例では、Pointcutだけのbundle `selectors` から条件を取り出す。

```julia
module TraceTools
using AspectWeaver

const calls = PC(:call_function; pattern=:identity)
const selectors = AspectBundle(@__MODULE__; pointcuts=(calls=calls,))
record!(sink, value) = push!(sink, value)

function make_bundle(sink; tag=:trace)
    helper = GlobalRef(@__MODULE__, :record!)
    before = @AdviceBeforeWithArgs(:typed, jp ->
        :((refs, info) -> $helper($sink, ($(QuoteNode(tag)), info.args[1]))))
    AspectBundle(@__MODULE__; pointcuts=(calls=calls,),
        aspects=(trace=Aspect(calls, before),))
end
end

module SelectiveClient
using AspectWeaver
using ..TraceTools

const events = Symbol[]
const calls = TraceTools.selectors.pointcuts.calls
const local_aspects = [Aspect(calls,
    @AdviceBefore(jp -> :(() -> push!($events, :local))))]
@weave local_aspects begin
    result = identity(8)
end
@assert result == 8
@assert events == [:local]
end
```

取り出したPointcutは、`select_joinpoints(expr, calls)` による調査や、`|`・`&` による[Pointcutの合成](pointcuts.md#Pointcut同士を組み合わせる)にも使える。

## 複数bundleの合成と名前

複数の提供元を使う場合は、`inspect_aspects(first, rest...)` で一つのsnapshotを作り、そのsnapshotを変換APIへ渡す。次の例では、別の提供元にも同じentry名 `trace` を使っている。

```julia
module TraceTools
using AspectWeaver

const calls = PC(:call_function; pattern=:identity)
const selectors = AspectBundle(@__MODULE__; pointcuts=(calls=calls,))
record!(sink, value) = push!(sink, value)

function make_bundle(sink; tag=:trace)
    helper = GlobalRef(@__MODULE__, :record!)
    before = @AdviceBeforeWithArgs(:typed, jp ->
        :((refs, info) -> $helper($sink, ($(QuoteNode(tag)), info.args[1]))))
    AspectBundle(@__MODULE__; pointcuts=(calls=calls,),
        aspects=(trace=Aspect(calls, before),))
end
end

module AuditTools
using AspectWeaver
using ..TraceTools

function make_bundle(sink)
    helper = GlobalRef(Base, :push!)
    after = @AdviceAfter(jp -> :(() -> $helper($sink, :audit)))
    AspectBundle(@__MODULE__;
        aspects=(trace=Aspect(TraceTools.calls, after),))
end
end

module CombinedClient
using AspectWeaver
using ..TraceTools
using ..AuditTools

const events = Any[]
const trace = TraceTools.make_bundle(events; tag=:combined)
const audit = AuditTools.make_bundle(events)
const selected = inspect_aspects(trace, audit)
const preview = preview_weave(:(identity(9)), selected)
@assert isempty(events)
println(preview.summary)
const output = weave(:(identity(9)), selected)
@assert Core.eval(@__MODULE__, output) == 9
@assert events == Any[(:combined, 9), :audit]
@assert trace.aspects.trace.name != audit.aspects.trace.name
end
```

```text
(selected_count = 2, applied_count = 2, issue_count = 0, kinds = Dict(:matched => 2))
```

bundle内の `Aspect.name` は、渡したAspectの既存名を置き換え、ownerの `fullname` とNamedTupleのkeyを `.` でつないだSymbolになる。通常、上の例なら `Symbol("Main.TraceTools.trace")` と `Symbol("Main.AuditTools.trace")` である。優先順位の指定には、`trace.aspects.trace.name => audit.aspects.trace.name` のように実際の名前を使える。`AspectBundle(owner; instance=:audit, ...)` のようにinstance名のSymbolを指定すると、ownerの後ろに `[instance]` を挟み、`Symbol("Main.TraceTools[audit].trace")` のような名前になる。instance名とkeyに含まれる `\`、`[`、`]`、`.` は、前に `\` を付けて書くため、instance名とkeyの組が異なれば名前も異なる。既定の `instance=nothing` では名前は変わらない。指定した値は `bundle.instance` で参照できる。

Aspectの登録順はbundleを渡した順、その中ではNamedTupleの宣言順である。先に登録したAspectほど外側の層になる。`precedence` を指定した場合の順序とAdviceの実行順は[Aspectの優先順位](advices.md#Aspectの優先順位)を参照する。

同じ完全修飾名を含む合成はエラーである。同じownerのfactoryを2回呼び、同じkeyを持つ結果を合成した場合も該当する。衝突するbundleは別々の利用先で使う。同じfactoryを監査用と計測用など別の設定で同時に適用する場合は、factoryが `instance` keywordを `AspectBundle` へ渡すようにし、`make_bundle(audit_sink; instance=:audit)` と `make_bundle(metrics_sink; instance=:metrics)` のように異なるinstance名で作る。instance名なしの結果とinstance名ありの結果は名前が異なるので合成できるが、同じinstance名同士は衝突する。factoryを変えられない場合は、既存の `Aspect(pc, advices; name=...)` で異なる名前のAspectを作り、配列へまとめる。ownerの `fullname` が同じ動的Module同士でも衝突し得る。

## Introductionと利用先への登録

IntroductionはAspectとは別の順序付きの処理として保持する。bundleには `introductions=[intro]` で渡せる。複数bundleのsnapshotでは各bundleのIntroductionを順に連結する。`introductions` keywordを明示すると、既定のIntroduction全体を置き換える。空の `Introduction[]` を指定すれば除外できる。

次の例では、提供元のhelperを呼ぶメソッドを利用先の `Widget` に追加する。繰り返し `@asp` を使うため、利用先で `setupasp` を呼んでいる。

```julia
module WidgetTools
using AspectWeaver

record!(sink, value) = push!(sink, value)
function make_bundle(sink)
    helper = GlobalRef(@__MODULE__, :record!)
    intro = Introduction(PC(:struct; pattern=:Widget), target ->
        :(payload(x::$(target.typeexpr)) = $helper($sink, x.value)))
    AspectBundle(@__MODULE__; introductions=[intro])
end
end

module RegisteredClient
using AspectWeaver
using ..WidgetTools

const events = Int[]
const bundle = WidgetTools.make_bundle(events)
setupasp(bundle; scope=@__MODULE__)
@asp begin
    struct Widget
        value::Int
    end
end
payload(Widget(5))
@assert events == [5]
end
```

`setupasp(bundle; scope=@__MODULE__)` の登録先は呼出元の利用先moduleである。複数bundleなら、先に合成したsnapshotを `setupasp(selected; scope=@__MODULE__)` へ渡す。`@setupasp bundle` も使える。登録と後続マクロの評価順は[トップレベルの織込み](weave.md)に従う。外部moduleの既存関数へメソッドを追加する名前は、`Provider.method(...)` のような修飾構文で書く。型注釈や衝突判定の制約は[Introduction](introductions.md)を参照する。

## helperの束縛、状態と可搬性

generatorが返すASTの裸の名前は、利用先で解決される（[カウンターの置き場所](usage-patterns.md#カウンターの置き場所)）。提供元の関数を呼ぶ場合は、例のように `GlobalRef(provider, :helper)` をASTへ埋め込むか、`:(() -> $callback())` のようにcallableを補間する。bundleは任意のASTの名前を書き換えず、Introductionのメソッド本体にも同じ規則が適用される。Pointcutの `RuntimeIf(:pred)` や `RuntimeIf(:(Provider.pred))` も利用先で解決するため、`using Provider: bundle` のようにbundleだけをimportした利用先では名前が見つからない。提供元の述語は `RuntimeIf(GlobalRef(@__MODULE__, :pred))` と書けば、利用先の名前によらず提供元の束縛で判定する（[実行時の条件](pointcuts.md#実行時の条件)）。この条件はDSLの文字列へ書き出せない。

bundleはPointcutやAdvice、generatorのクロージャ、記録先、IOなどの参照を保持し、深いコピーは行わない。そのため、同じ記録先を渡せば利用先同士で共有する。記録を分ける場合は、factoryへ別々の記録先を渡す。

bundleはシリアライズ形式や別プロセスへのクロージャ転送を提供しない。`string(pc)` で文字列にできるのはPointcutであり、Aspectやbundle全体ではない。

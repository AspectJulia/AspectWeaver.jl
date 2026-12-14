# CSV・DataFrames・Optimの実ソースを調べて織り込む

[English](../en/sample-usage.md)

このページは2つの部分からなる。前半は、実ソースで見つかった3つの構文を含む関数に織り込む例で、AspectWeaverだけで実行できる。後半は、CSV.jl・DataFrames.jl・Optim.jlのソースで選択・織込み・返値を確かめる手順である。後半には、3ライブラリのソースを置いた `.sample/` と、依存を解決済みの環境が要る。`.sample/` はリポジトリに含まれないので、利用者が用意する。

## 3構文を含む関数への織込み

実ソースで見つかった非空の型付き配列リテラル、sole varargsの無名関数、macro左辺の代入を、Baseだけで動く小さな関数にした例。既存のroot projectで実行でき、sample用packageのimportは不要である。ここで使うplain Adviceは、WithArgsによる引数情報を受け取らない `@AdviceBefore` である。

```julia
using AspectWeaver

input = quote
    function sample_bytes(EMPTY_BYTES, col)
        Vector{UInt8}[EMPTY_BYTES, col.extra, col.adopted...]
    end
    function sample_varargs()
        f = function(x...)
            sum(x)
        end
        f(1, 2, 3)
    end
    function sample_view!(Id, idxs, scale)
        @. @view(Id[idxs]) = scale * true
        Id
    end
end
before = @AdviceBefore(jp -> :(() -> (sample_count[] += 1)))
names = (:sample_bytes, :sample_varargs, :sample_view!)
aspects = [Aspect(AspectWeaver.PointcutExecutionFunction(name), before)
           for name in names]

for strict in (false, true)
    report = inspect_support(input, [AspectWeaver.PointcutExecutionFunction(nothing)]; strict=strict)
    @assert report.indexing.status == :success
    @assert only(report.selections).stage.status == :success
    preview = preview_weave(input, aspects; strict=strict)
    @assert preview.summary.selected_count == 3
    @assert preview.summary.applied_count == 3
    println((strict=strict, summary=preview.summary))
    output = weave(input, aspects; strict=strict)
    for (code, expected_count) in ((input, 0), (output, 3))
        mod = Module(gensym(:SyntaxExample))
        Core.eval(mod, :(sample_count = Ref(0)))
        Core.eval(mod, code)
        bytes = Base.invokelatest(getfield, mod, :sample_bytes)
        varargs = Base.invokelatest(getfield, mod, :sample_varargs)
        view! = Base.invokelatest(getfield, mod, :sample_view!)
        col = (extra=UInt8[2], adopted=[UInt8[3], UInt8[4]])
        @assert Base.invokelatest(bytes, UInt8[], col) == [UInt8[], UInt8[2], UInt8[3], UInt8[4]]
        @assert Base.invokelatest(varargs) == 6
        Id = zeros(2, 2)
        @assert Base.invokelatest(view!, Id, [1, 4], 2.0) === Id
        @assert Id == [2.0 0.0; 0.0 2.0]
        count = Base.invokelatest(getfield, mod, :sample_count)
        @assert count[] == expected_count
    end
end
```

```text
(strict = false, summary = (selected_count = 3, applied_count = 3, issue_count = 0, kinds = Dict(:matched => 3)))
(strict = true, summary = (selected_count = 3, applied_count = 3, issue_count = 0, kinds = Dict(:matched => 3)))
```

各strict設定で、選択・適用は外側の名前付き関数3件である。未計装と織込み後で返値・更新した配列を比較し、counterは未計装で0、織込み後で3を期待する。

`Vector{UInt8}[...]` は外側の参照joinpointを持たず、内部の実行可能な式を探索する。`T[...]` のようなSymbol基底は参照として選択する。`function(x...)` 自体を選ぶ場合は `PC(:execution_anonymous_function)` を使う。macro左辺の代入には代入joinpointがなく、raw `@.` の内部への実Advice適用はgenerator実行前に拒否する。上の例は外側の関数を選ぶため、この制限に触れない。詳しくは[ASTの構文対応](syntax.md)を参照する。`@generated` 関数へのAdviceは[Advice](advices.md#@generated-関数へのAdvice)にある。

## 実ソースで確認する

CSV.jl・DataFrames.jl・Optim.jlのソースから関数を選び、Adviceを織り込み、元の返値を保ったままcounterが増えることを確認する。手順全体の実装は `scripts/check_sample_usage.jl` にある。

対象は各ライブラリから取り出した1関数である。関数宣言を新しいmoduleへ評価するため、import済みの `CSV`・`DataFrames`・`Optim` や元のソースファイルは書き換えない。ファイル全体の対応検査と、取り出した関数の実行確認を分けて進める。

### 既存環境で実行する

この例には、AspectWeaverの依存が解決済みのroot projectと、3ライブラリおよびその依存を読み込める解決済みのproject・depotが必要である。リポジトリのルートで次を実行する。

```powershell
$sampleEnv = '<sample環境のディレクトリ>'
$sampleJulia = '<Juliaの実行ファイル>'
$sampleDepot = (Resolve-Path '<sample用depotのディレクトリ>').Path
$env:JULIA_DEPOT_PATH = "$sampleDepot;$env:USERPROFILE/.julia"
$env:JULIA_LOAD_PATH = '@;@v#.#;@stdlib'
$env:JULIA_PKG_OFFLINE = 'true'
$env:JULIA_PKG_PRECOMPILE_AUTO = '0'
$env:JULIA_NUM_THREADS = '1'
$env:OPENBLAS_NUM_THREADS = '1'
& $sampleJulia --startup-file=no --history-file=no --compiled-modules=existing `
  --project=. scripts/check_sample_usage.jl $sampleEnv
```

`$sampleJulia`・`$sampleEnv`・`$sampleDepot` の `<...>` は、手元にある既存のJuliaの実行ファイル、解決済みのsample環境とdepotのパスに置き換える。`--compiled-modules=existing` を使うため、依存のキャッシュも準備済みである必要がある。この手順は依存の導入やダウンロードを行わない。スクリプトは、AspectWeaverがこのリポジトリから、3ライブラリが `.sample/` から読み込まれたことを確かめ、別の場所の同名packageを読み込んだ場合は停止する。

最後の `SAMPLE_USAGE_PASS` が完了の目印である。各 `EXAMPLE` 行の `PASS` は、選択1件・適用1件、元package／未計装／織込み後の返値の一致、counterが0から1へ増えたことを表す。`SUPPORT` と `FAILURE` 行はファイル全体の検査結果で、失敗しても独立した3関数の確認は続く。

### 対象ソースとsnapshotを確かめる

スクリプトは各ライブラリのソースをリポジトリ直下の `.sample/` から読み、バージョンはその `Project.toml` の値を出力する。今回はいずれも2026年11月4日時点の最新リリースである。同じバージョンでもソースが変わる場合があるため、スクリプトは使用したファイルと抽出範囲のSHA-256も出力する。

| ライブラリ | ソースファイル | 関数宣言 | バージョン |
| :--- | :--- | :--- | :--- |
| CSV | `.sample/CSV.jl/src/tables.jl` | `_unescapedlength`、89–98行 | 1.3.0 |
| DataFrames | `.sample/DataFrames.jl/src/other/utils.jl` | `split_indices`、152–158行 | 1.8.2 |
| Optim | `.sample/Optim.jl/src/utilities/assess_convergence.jl` | `Linfdist`、17–26行 | 2.3.2 |

2026年11月4日に確認したファイル全体のSHA-256は次のとおりである。行番号はこのsnapshotでの位置で、抽出処理は `function <名前>(` から `Meta.parse` で1宣言を読む。

| `.sample/` からの相対パス | SHA-256 |
| :--- | :--- |
| `CSV.jl/src/tables.jl` | `6b70b9d1c32b0af68491acdde6595fc2a5c0c19a75c24d70e81a9bde69cb5890` |
| `DataFrames.jl/src/other/utils.jl` | `aa61dc4260660501ab8245d9547a0bbc51ba13004e65f76928a370a20dcca647` |
| `Optim.jl/src/utilities/assess_convergence.jl` | `d35bc85d3c52fbe5a4434dd8207a1463506db570d4f836e3422c1beb950b4fac` |
| `CSV.jl/src/core.jl` | `b1df333e4029c3510fc191a019f264795e313ac495e644c85735e6670f0ccca6` |

スクリプトは環境、package、ファイル、抽出範囲のhashを出力する。結果を比べるときは、バージョン名だけでなくこれらの入力も揃える。

### ファイル全体の対応と選択対象を調べる

ソース文字列をASTへ解析し、名前付き関数の実行箇所を検査する。以下はスクリプトの `inspect_file` と同じAPIの使い方である。

```julia
using AspectWeaver
root = pkgdir(AspectWeaver)
path = joinpath(root, ".sample", "CSV.jl", "src", "tables.jl")
input = Meta.parseall(read(path, String); filename=path)
pc = AspectWeaver.PointcutExecutionFunction(nothing)
report = inspect_support(input, [pc]; dir=dirname(path), strict=false)
println(report.preparation.status)
println(report.indexing.status)
println(only(report.selections).stage.status)
```

```text
success
success
success
```

`dir=dirname(path)` は、ソース内のリテラル `include` を元ファイルの場所から解決するために渡す。工程が失敗した場合は `failure.stage`・`exception_type`・`message` を確認し、その入力の織込みへ進むかを判断する。工程結果の読み方は[部分対応の検査](inspection.md)を参照する。

検査とpreviewが内部で実行する処理は、[調査APIが実行する処理](debugging.md#調査APIが実行する処理)の表にまとめた。ソースとgeneratorの内容を確かめてから使う。

### 取り出した宣言へPointcutとAdviceを設定する

実行例では上表の関数宣言だけを元ファイルから取り出す。CSVの `_unescapedlength` を取り出したASTを `input` とした場合、名前を指定したPointcutとcounter用Adviceは次の形である。

```julia
using AspectWeaver

root = pkgdir(AspectWeaver)
path = joinpath(root, ".sample", "CSV.jl", "src", "tables.jl")
text = read(path, String)
start = findfirst("function _unescapedlength(", text)
@assert !isnothing(start)
input, next = Meta.parse(text, first(start); greedy=true)
pc = AspectWeaver.PointcutExecutionFunction(:_unescapedlength)
advice = @AdviceBefore(jp -> :(() -> (sample_count[] += 1)))
aspects = [Aspect(pc, advice)]
preview = preview_weave(input, aspects; strict=false)
@assert preview.summary.selected_count == 1
@assert preview.summary.applied_count == 1
println(preview.summary)
output = weave(input, aspects; strict=false)
```

```text
(selected_count = 1, applied_count = 1, issue_count = 0, kinds = Dict(:matched => 1))
```

`PointcutExecutionFunction` は関数定義の実行箇所を選ぶ。DataFramesでは `:split_indices`、Optimでは `:Linfdist` に名前を変える。Adviceのgeneratorはコールバックを表すASTを返し、コールバックが対象関数の呼出し時に `sample_count[]` を増やす。previewとweaveだけでは、そのcounterは増えない。

### 隔離moduleで返値とcounterを確認する

未計装の宣言と織込み後の宣言は、それぞれ新しい `Module(gensym(...))` へ `Core.eval` する。実行時に必要な名前は次のように補う。

| 対象 | 明示する束縛 | 確認する入力と返値 |
| :--- | :--- | :--- |
| CSV `_unescapedlength` | Baseの名前、counter用 `Ref(0)` | `a""bc` のbyte列、開始1、長さ5、escapeとquoteは `UInt8('"')` → `4` |
| DataFrames `split_indices` | ローカルDataFramesの `split_to_chunks`、counter用 `Ref(0)` | `(64, 8)` → `1:8` から `57:64` までの8区間 |
| Optim `Linfdist` | `Broadcast = Base.Broadcast`、counter用 `Ref(0)` | `([1., 3.], [2., 1.])` → `2.0` |

DataFramesの返値はgeneratorなので、`collect` して区間を比較する。各呼出しには入力のコピーを渡し、元packageの関数、未計装の抽出関数、織込み後の抽出関数の返値を比べる。`Core.eval` 後に作った関数の呼出しと、新しいmodule内の束縛の取得には、world ageに対応するため `Base.invokelatest` を使う。

3者の値が一致し、未計装moduleのcounterが0、織込み後moduleのcounterが1であれば、この入力でBefore Adviceの効果と返値を確認できたことになる。補った束縛は元ライブラリの依存をすべて再現するものではない。package全体の織込み、import済みmoduleの置換、全入力での意味等価性は、この確認の範囲に含まない。

別の関数へ広げる場合は、まず元ソースと依存する名前を確認し、`inspect_support` で失敗工程と診断を調べる。そのうえで対象を絞ったPointcutを作り、previewと隔離moduleでの比較へ進む。[調査API](debugging.md)、[Adviceの返値と実行順](advices.md)、[ソース読込み](source-api.md)に各操作の契約がある。

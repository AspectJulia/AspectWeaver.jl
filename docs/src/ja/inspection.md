# 部分対応の検査と準備済み入力の再利用

[English](../en/inspection.md)

未対応の構文や選択時のエラーを調べるには `inspect_support` を使う。同じ入力を繰り返し選択・previewする場合は、`prepare_inspection_context` で準備した `InspectionContext` を再利用できる。通常の選択結果、previewのASTと診断の読み方は[選択と生成コードの調査](debugging.md)を参照。`inspect_support` の結果をCIやエディタ向けの値にする方法は[CIやエディタ向けのデータに変換する](report-data.md#CIやエディタ向けのデータに変換する)を参照。

## 失敗した工程と取得できた結果を調べる

`inspect_support(input::Expr, selectors::AbstractVector; dir=pwd(), strict=false, expand_dot_macro=false, detail=:full)` は、入力ASTの準備、構造indexの作成、各Pointcutによる選択を分けて報告する。`selectors` はPointcutの配列で、空配列も受け付ける。Pointcut以外を含む配列は `ArgumentError` になる。`strict` の既定値は、`weave` や `select_joinpoints` の `true` と異なり `false` である。未対応の構文があっても停止せず、診断として報告するためである。`weave` と同じ判定で調べる場合は `strict=true` を渡す。入力文字列の解析は含まない。ソース文字列は[ソース文字列を解析して調べる](#ソース文字列を解析して調べる)の `inspect_support_source` で調べる。結果の形は[多くのPointcutの結果をまとめて持つ](#多くのPointcutの結果をまとめて持つ)を参照。

```julia
using AspectWeaver

input = :(identity(1))
pc = PC(:call_function; pattern=:identity)
report = inspect_support(input, [pc])
@assert report.preparation.status == :success
@assert report.indexing.status == :success
@assert report.selections[1].stage.status == :success
@assert length(report.selections[1].result.occurrences) == 1
@assert input == :(identity(1))
println((report.preparation.status, report.indexing.status,
    report.selections[1].stage.status))
display(report.selections[1].result.occurrences)
```

```text
(:success, :success, :success)
1-element Vector{JoinPointOccurrence}:
 JoinPointOccurrence(1, "/call[@name='identity'][@argc='1']", :call, AspectWeaver.Weaving.FunctionCallNode, JoinPointLocation((1,), nothing, nothing, Symbol[]))
```

`SupportInspection` は次のフィールドを持つ。

| フィールド | 内容 |
| :--- | :--- |
| `preparation` | コピー、include読込み、属性処理の工程結果 |
| `indexing` | 構造indexを作る工程の結果 |
| `prepared_input` | 準備したAST。取得できない場合は `nothing` |
| `diagnostics` | 今回取得できた診断 |
| `selections` | 渡した各Pointcutに対応する `SupportSelection` の列 |
| `included_files` | 前処理で読んだファイルの `IncludedFile` の列。準備が失敗した場合は失敗までに読んだファイル。[前処理で読んだファイルを調べる](#前処理で読んだファイルを調べる)を参照 |

各工程の `InspectionStage.status` は `:success`、`:error`、`:not_run` のいずれかである。失敗した工程の `failure` は次のフィールドを持つ `InspectionFailure` で、成功と未実行の工程では `nothing` になる。

| フィールド | 内容 |
| :--- | :--- |
| `stage` | `:preparation`、`:indexing`、`:selection` のいずれか。`inspect_support_source` の解析の失敗では `:parsing` |
| `selector_index` | 選択に失敗したPointcutの番号。準備・index作成の失敗では `nothing` |
| `exception_type` | 例外の型 |
| `message` | 例外のメッセージ |
| `location` | 位置を取得できた場合の `JoinPointLocation`。取得できない場合は `nothing` |

準備に成功してindex作成に失敗した場合は、`prepared_input` に準備済みASTが残る。

`SupportSelection` は `selector_index`、`stage`、`result` を持つ。準備やindex作成で失敗しても、各Pointcutに対応する要素は残る。実行しなかった選択と失敗した選択の `result` は `nothing` なので、選択件数を0件として扱わず、先に `stage.status` を確認する。あるPointcutの選択が失敗しても、ほかのPointcutの結果は保持する。

次の例のように、不正なXPathの選択が失敗しても、後続のPointcutの結果を確認できる。

```julia
using AspectWeaver

bad = @PointcutXPath("//*[")
good = PC(:call_function; pattern=:identity)
report = inspect_support(:(identity(1)), [bad, good])
@assert report.selections[1].stage.status == :error
@assert report.selections[1].stage.failure.stage == :selection
@assert report.selections[1].result === nothing
@assert report.selections[2].stage.status == :success
@assert length(report.selections[2].result.occurrences) == 1
display(report.selections[1].stage)

mktempdir() do dir
    failed = inspect_support(:(include("missing.jl")), [good]; dir=dir)
    @assert failed.preparation.status == :error
    @assert failed.indexing.status == :not_run
    @assert failed.prepared_input === nothing
    @assert failed.selections[1].stage.status == :not_run
    @assert failed.selections[1].result === nothing
    println((failed.preparation.failure.stage, failed.preparation.failure.exception_type))
end
```

```text
InspectionStage(:error, InspectionFailure(:selection, 1, EzXML.XMLError, "XMLError: Invalid expression from XPath module (code: 1207, line: 0)", nothing))
(:preparation, SystemError)
```

検査で捕捉した予期しない例外も `:error` になる。割込み、メモリ不足、スタックオーバーフローは再送出する。通常の `select_joinpoints`、`weave`、`preview_weave` は例外を送出する。

工程が `:success` でも、`strict=false` で残した未対応構文の診断を `diagnostics` で確認する。

## ソース文字列を解析して調べる

エディタの編集中のバッファやCIで読んだファイルのように、入力がソース文字列の場合は `inspect_support_source(source::AbstractString, selectors::AbstractVector; filename="none", dir=pwd(), strict=false, expand_dot_macro=false, detail=:full)` を使う。`Meta.parseall(source; filename)` で解析し、解析の工程の結果と `inspect_support` の結果をまとめた `SourceSupportInspection` を返す。`filename` は行の位置に記録するファイル名で、ファイルを読まない。ほかのキーワードは `inspect_support` と同じである。

| フィールド | 内容 |
| :--- | :--- |
| `parsing` | 解析の工程の `InspectionStage` |
| `incomplete` | 未完成のソース（閉じていない `function` や括弧、文字列など）で解析に失敗した場合は `true`。成功と、構文の誤りによる失敗では `false` |
| `support` | `detail=:full` では `SupportInspection`、`detail=:compact` では `CompactSupportInspection`、`detail=:counts` では `CountSupportInspection` |

解析の結果の構文木に `Expr(:error, ...)` か `Expr(:incomplete, ...)` があれば、先頭の式が正しくても、ソース全体の解析を失敗とする。このとき `parsing` は `:error` で、`failure` の `stage` は `:parsing`、`exception_type` はふつう `Base.Meta.ParseError`、`location` は誤りを含む文の行のファイル名と行番号を持ち、`position` は空のタプルになる。`support` の準備とindex作成は `:not_run`、`prepared_input` は `nothing`、診断と読んだファイルは空で、各Pointcutの選択は `:not_run` で結果を持たない（`result`、`occurrences`、`guarded` が `nothing`）。解析に成功した場合は、`support` は解析したASTを `inspect_support` に渡した結果と同じで、後の工程の失敗や未対応の構文の診断もそこで調べる。空文字列や、選ぶ対象のないソースは、解析に成功して0件の選択になるので、解析の失敗と区別できる。`included_files(report)` は `support` の読んだファイルを返す。`report_data(report)` と `report_json(report)` は、`report.support` のreportに解析の工程 `parsing` と `incomplete` を足した値になる（[版2で足したフィールド](report-data.md#版2で足したフィールド)）。`selectors` と `detail` の誤りは、解析の前に `ArgumentError` になる。

```julia
using AspectWeaver

pc = PC(:call_function; pattern=:identity)
ok = inspect_support_source("a = identity(1)\nidentity(a)\n", [pc]; filename="buffer.jl")
@assert ok isa SourceSupportInspection{SupportInspection}
@assert ok.parsing.status == :success
@assert length(ok.support.selections[1].result.occurrences) == 2

unfinished = inspect_support_source("identity(1)\nfunction f(", [pc]; filename="buffer.jl")
@assert unfinished.parsing.status == :error
@assert unfinished.incomplete
@assert unfinished.support.preparation.status == :not_run
@assert unfinished.support.selections[1].result === nothing
location = unfinished.parsing.failure.location
println((unfinished.parsing.failure.stage, unfinished.parsing.failure.exception_type,
    location.file, location.line))

broken = inspect_support_source("identity(1)\ny = )\n", [pc])
@assert broken.parsing.status == :error && !broken.incomplete

empty = inspect_support_source("", [pc])
@assert empty.parsing.status == :success
println(length(empty.support.selections[1].result.occurrences))
```

```text
(:parsing, Base.Meta.ParseError, "buffer.jl", 2)
0
```

## 多くのPointcutの結果をまとめて持つ

`inspect_support` は既定（`detail=:full`）で、成功した選択ごとに準備済みASTと診断のコピーを持つ `SelectionResult` を作る。Pointcutが多い場合や入力が大きい場合は、`detail=:compact` を渡すと、準備済みASTと診断を全体で1つだけ持つ `CompactSupportInspection` を返す。工程の判定、診断、読んだファイル、各Pointcutのoccurrenceとその位置は、既定の結果と同じである。

`CompactSupportInspection` は `SupportInspection` と同じ名前のフィールド `preparation`、`indexing`、`prepared_input`、`diagnostics`、`selections`、`included_files` を持つ。`prepared_input` は全体で1つの準備済みASTで、`selections` は `CompactSupportSelection` の列である。`CompactSupportSelection` は次のフィールドを持ち、ASTと診断を持たない。

| フィールド | 内容 |
| :--- | :--- |
| `selector_index` | 渡したPointcutの番号 |
| `stage` | 選択の `InspectionStage` |
| `occurrences` | 選んだ `JoinPointOccurrence` の列。位置は `prepared_input` を指す。実行しなかった選択と失敗した選択では `nothing` |
| `guarded` | 実行時の条件にも依存するoccurrenceのID。`occurrences` が `nothing` の選択では `nothing` |

独立したASTを持つ結果が必要な場合だけ、次の関数で作る。作った結果は `prepared_input`、occurrence、診断、IDとファイルの一覧をコピーするので、変更しても元の結果やほかに作った結果には影響しない。

| 関数 | 結果 |
| :--- | :--- |
| `SelectionResult(report, i)` | `i` 番目の選択の `SelectionResult`。既定の `inspect_support` が返す結果と同じ内容になる。成功しなかった選択は `ArgumentError`、範囲外の番号は `BoundsError` になる |
| `SupportInspection(report)` | 既定の `inspect_support` と同じ内容の `SupportInspection` |

`report_data` と `report_json` は、`CompactSupportInspection` を既定の結果と同じ値に変換する。`included_files(report)` も使える。`prepared_input` はコピーせずに返すので、変更するとその後に作る結果にも反映される。変更する場合は先に `copy` する。`detail` に `:full`、`:compact`、`:counts` 以外を渡すと `ArgumentError` になる。

```julia
using AspectWeaver
input = quote
    identity(1)
    g(x) = identity(x)
end
selectors = [
    PC(:call_function; pattern=:identity),
    @PointcutXPath("//*["),
    PC(:execution_function),
]
report = inspect_support(input, selectors; detail=:compact)
@assert report isa CompactSupportInspection
@assert [s.stage.status for s in report.selections] == [:success, :error, :success]
@assert report.selections[2].occurrences === nothing
println([o.location.position for o in report.selections[1].occurrences])

result = SelectionResult(report, 1)
@assert result.selection_input == report.prepared_input
@assert result.selection_input !== report.prepared_input
@assert try
    SelectionResult(report, 2)
    false
catch err
    err isa ArgumentError
end
full = SupportInspection(report)
@assert full.selections[3].result.selection_input !== result.selection_input
@assert report_data(report) == report_data(inspect_support(input, selectors))
```

```text
Tuple{Int64, Vararg{Int64}}[(2,), (4, 2, 2)]
```

## 件数だけを調べる

CI、要約、dashboardのように件数だけが要る場合は、`detail=:counts` を渡す。`inspect_support` は `CountSupportInspection` を返し、各Pointcutのoccurrenceの件数と、実行時の条件にも依存するoccurrenceの件数だけを持つ。occurrenceを作らないので、表示用のパスと位置の文字列を作らない。準備済みASTも持たない。工程の判定、診断、読んだファイル、各件数は、既定の結果と同じである。選択には、既定の結果と同じindexと問合せの結果のcacheを使う。

`CountSupportInspection` はフィールド `preparation`、`indexing`、`diagnostics`、`selections`、`included_files` を持つ。診断と失敗は、`SupportInspection` と同じ位置の情報を持つ。`selections` は `CountSupportSelection` の列で、`CountSupportSelection` は次のフィールドを持つ。

| フィールド | 内容 |
| :--- | :--- |
| `selector_index` | 渡したPointcutの番号 |
| `stage` | 選択の `InspectionStage` |
| `occurrence_count` | 選んだoccurrenceの件数。既定の結果の `length(result.occurrences)` と同じ。実行しなかった選択と失敗した選択では `nothing` |
| `guarded_count` | 実行時の条件にも依存するoccurrenceの件数。既定の結果の `length(result.guarded)` と同じ。`occurrence_count` が `nothing` の選択では `nothing` |

`included_files(report)` も使える。`report_data` と `report_json` は、`detail` が `"counts"` のreportを返す。各選択は件数の `selected_count` と `guarded_count` を持ち、`occurrences` と `outer_constraints` は `nothing` になる。occurrenceと位置が要る場合は `detail=:compact` か `detail=:full` で調べ直す。`inspect_support_source` も同じ `detail` を受け付ける。

```julia
using AspectWeaver
input = quote
    identity(1)
    g(x) = identity(x)
end
selectors = [
    PC(:call_function; pattern=:identity),
    @PointcutXPath("//*["),
    PC(:call_function; pattern=:identity) & RuntimeIf(:enabled),
]
counts = inspect_support(input, selectors; detail=:counts)
@assert counts isa CountSupportInspection
full = inspect_support(input, selectors)
@assert [s.occurrence_count for s in counts.selections] ==
    [isnothing(s.result) ? nothing : length(s.result.occurrences) for s in full.selections]
println([(s.stage.status, s.occurrence_count, s.guarded_count) for s in counts.selections])
```

```text
Tuple{Symbol, Any, Any}[(:success, 2, 0), (:error, nothing, nothing), (:success, 2, 2)]
```

## 外側のマクロの制約を調べる

`@view`・`@simd`・`Threads.@threads`・`@kwdef` の直接の引数（`Threads.@threads` が内包表記を受け付けるJuliaでは、その内包表記とgeneratorも）や、`for` を重ねたgeneratorの外側のgenerator、型付きの内包表記のgeneratorは、外側のマクロや構文が決まった形の式を求める。展開していない `@.` の引数の中の式と、融合したbroadcastの内側のbroadcastも、外側の式がそのままの形を求める。`outer_constraints` は、選んだoccurrenceのうちこうした位置にあるものについて、weaveと同じ判定で制約を返す。制約のないoccurrenceは結果に含めない。結果も入力も変更しない。

| 呼出し | 対象 |
| :--- | :--- |
| `outer_constraints(result::SelectionResult)` | `select_joinpoints` の結果、`SupportInspection` の各 `result`、`SelectionResult(report, i)` |
| `outer_constraints(report::CompactSupportInspection, i)` | `detail=:compact` の `i` 番目の選択。成功しなかった選択は `ArgumentError`、範囲外の番号は `BoundsError` になる |
| `outer_constraints(input::Expr, occurrences)` | 位置が `input` を指すoccurrenceの列。previewでは `preview.selection_input` と `preview.selections[i].occurrences` を渡す |

結果はoccurrenceの順に並ぶ `OuterConstraint` の列で、各要素は次のフィールドを持つ。

| フィールド | 内容 |
| :--- | :--- |
| `occurrence_id` / `position` | occurrenceの `id` と `location.position` |
| `outer` | 外側のマクロの名前（`Symbol("@view")`・`Symbol("@simd")`・`Symbol("@threads")`・`Symbol("@kwdef")`）、`for` を重ねたgeneratorの `:flatten`、型付きの内包表記の `:typed_comprehension`、展開していない `@.` の引数の `Symbol("@.")`、融合したbroadcastの内側の `:broadcast` |
| `required` | その位置に求める式のhead（`:ref`・`:for`・`:struct`・`:generator`）。`Symbol("@.")` と `:broadcast` では、その位置にある式のhead（`:call`・`:.` など）をそのまま保つ |
| `transformation` | weaveがAdviceを付けるときの変換。`:wrap` は式をblockで包む。`:flatten_call` は `for` を重ねたgeneratorを、Juliaのloweringと同じ `Base.Flatten`・`collect` の呼出しに書き換える。`:collect_typed` は型付きの内包表記を、型より先に反復を評価する呼出しに書き換える |
| `supported` | この位置でAdviceとCFlowの入口を受け付けるか |
| `message` | 受け付けない場合に `weave` が出す `ArgumentError` のメッセージ。受け付ける場合は `nothing` |
| `remedy` | 受け付けない場合の、代わりに選ぶ式の候補。受け付ける場合は `nothing` |

`Symbol("@.")` と `:broadcast` の位置は常に `supported=false` になる。`@.` の引数は `expand_dot_macro=true` で展開すると、融合したbroadcastは一番外側のbroadcastを選ぶと制約がなくなる。マクロの引数が `@.` の引数の中にもある場合は、weaveと同じく `Symbol("@.")` の制約を返す。`supported=false` の位置は、`strict=false` でもweaveが `ArgumentError` にする。この場合はpreviewも作れない。Adviceを持たないAspectはその位置を変えずに残し、previewの `plans` では `:skipped_inactive` になる。`for` を重ねたgeneratorと型付きの内包表記の判定は、実行しているJuliaのloweringによる。`@.` を除き、マクロの引数より内側の式には制約がない。

```julia
using AspectWeaver

input = quote
    A = zeros(3)
    Base.@view A[1:2]
    A[1]
end
pc = @PointcutReference(:A)
result = select_joinpoints(input, pc)
@assert length(result.occurrences) == 2
constraint = only(outer_constraints(result))
@assert constraint.occurrence_id == result.occurrences[1].id
@assert constraint.outer === Symbol("@view") && constraint.required === :ref
@assert !constraint.supported
err = try
    weave(input, [Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))])
    nothing
catch e
    e
end
@assert err isa ArgumentError && err.msg == constraint.message
println((constraint.position, constraint.transformation, constraint.remedy))

preview = preview_weave(input, [Aspect(pc, AspectWeaver.Advices())])
selection = only(preview.selections)
@assert outer_constraints(preview.selection_input, selection.occurrences) ==
    [constraint]
```

```text
((4, 3), :wrap, "select an expression inside the `ref` argument of @view")
```

## 準備済み入力を再利用する

`prepare_inspection_context(input; dir=pwd(), strict=true, expand_dot_macro=false, query_cache_capacity=nothing)` は、入力と準備の設定を保持する `InspectionContext` を作る。作成したcontextは `select_joinpoints`、`preview_weave`、`suggest_pointcuts` の第1引数に渡す。`query_cache_capacity` は[選択のキャッシュを調べて消す](#選択のキャッシュを調べて消す)を参照。

`preview_weave(context, ...)` の第2引数には、`Aspect` の配列、設定snapshot、`AspectBundle` を渡せる。`preview_weave(context, bundle; config, sym_prefix, precedence, introductions, kwargs...)` は、`inspect_aspects(bundle; config, sym_prefix, precedence, introductions)` で作ったsnapshotを `preview_weave(context, snapshot; kwargs...)` に渡したときと同じ結果を返す。`config` の既定はcontextの `strict` と `expand_dot_macro` に合わせる。contextと違う値を指定すると `ArgumentError` になる。`introductions` を省略するとbundleのIntroductionを使い、指定すると置き換える。ほかのkeywordは、`diagnostics`、`preserve_source`、`call_scope`、`detail` である。

contextの作成は通常の選択と同じくstrictの規則に従い、準備やindex作成の失敗は送出する。失敗した工程と部分結果が必要な場合は `inspect_support` を使う。

```julia
using AspectWeaver

input = :(identity(1))
pc = PC(:call_function; pattern=:identity)
context = prepare_inspection_context(input)
first = select_joinpoints(context, pc)
second = select_joinpoints(context, pc)
@assert length(first.occurrences) == 1
@assert length(second.occurrences) == 1
display(first.occurrences)

aspect = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))
preview = preview_weave(context, [aspect])
@assert preview.summary.selected_count == 1
@assert preview.summary.applied_count == 1
@assert input == :(identity(1))
println(preview.summary)
```

```text
1-element Vector{JoinPointOccurrence}:
 JoinPointOccurrence(1, "/call[@name='identity'][@argc='1']", :call, AspectWeaver.Weaving.FunctionCallNode, JoinPointLocation((1,), nothing, nothing, Symbol[]))
(selected_count = 1, applied_count = 1, issue_count = 0, kinds = Dict(:matched => 1))
```

contextは作成時の元AST、読込み済みのinclude、準備設定のsnapshotである。元ASTやinclude先ファイルを変更しても自動では更新しないため、変更を反映する場合は新しいcontextを作る。

`context.rawinput`、`context.selection_input`、`context.diagnostics` は、それぞれ元AST、準備済みAST、準備中の診断のコピーを返す。`context.dir` は絶対パスで、`context.strict` と `context.expand_dot_macro` は作成時の設定である。

`preview_weave(context, aspects; config, sym_prefix, diagnostics, precedence, introductions, preserve_source, detail)` と、設定snapshotを渡す `preview_weave(context, snapshot; diagnostics, preserve_source, detail)` を使える。`detail` は[保存する項目を減らす](debugging.md#保存する項目を減らす)を参照。`config.strict` または `snapshot.config.strict` と `expand_dot_macro` がcontextの設定と異なる場合は `ArgumentError` になる。`dir` や `strict` など、contextに対する呼出しで受け付けないkeywordを渡した場合もエラーになる。

選択・previewで返すASTや結果はコピーなので、呼出し側で変更してもcontextには影響しない。contextの内部フィールドを直接書き換える使い方はサポートしない。

入力ASTのペイロードは、通常の選択・weaveと同じコピー処理を通る。`GlobalRef` が参照するModuleの同一性は保持し、ASTへリテラルとして埋め込んだModuleオブジェクトと、Moduleを内側に持つためBaseが `deepcopy` を拒む値（展開後のdocstringの `:module => M` など）は複製せずそのまま共有する。それ以外の `deepcopy` できない値は、通常APIと同じ例外になる。

同じcontextは逐次使用する。同時呼出しや、generatorから同じcontextへ再入する使い方はサポートしない。並行して調査する場合は、処理ごとに別のcontextを作る。

## 選択のキャッシュを調べて消す

contextは、評価したXPathと合成の結果をキャッシュに保持し、`select_joinpoints`、`explain_selection`、`suggest_pointcuts`、Introductionを渡さない `preview_weave` の呼出しで使い回す。`selection_cache_stats(context)` は、キャッシュの状態を次のフィールドを持つ `NamedTuple` で返す。

| フィールド | 内容 |
| :--- | :--- |
| `entries` | 保持している結果の数 |
| `result_slots` | 保持している結果のoccurrenceの合計。同じ結果を複数のキーで保持する場合は、キーごとに数える |
| `hits` | キャッシュの結果で答えた参照の回数 |
| `misses` | 問合せを評価した参照の回数 |

回数はcontextの作成時、または直前の `clear_selection_cache!` からの値である。参照は合成の左右や `Within` の範囲ごとにも数えるため、1回の選択で複数回増えることがある。添字0の読み出し、短絡評価や連鎖比較の式、既定引数を選ぶPointcutは、呼出しごとに別のキャッシュを使い、回数に含まない。

`clear_selection_cache!(context)` は、保持している結果を捨てて回数を0に戻し、`context` を返す。準備済みのAST、XMLの索引、診断、読込み済みのincludeは残すので、includeを読み直さず、`@attr` の前処理もやり直さない。消去後の選択は問合せを評価し直し、同じoccurrenceのID・順序・位置を返す。消去前に返した結果は変わらない。

`prepare_inspection_context(input; query_cache_capacity=n)` は、保持する結果の数を `n` 以下にする。上限に達した後に評価した結果は、保持せずにそのまま返し、保持済みの結果は残す。既定の `nothing` は上限を設けない。0はキャッシュを使わない。負の値は `ArgumentError` になる。上限は結果を変えない。

添字0の読み出し、短絡評価や連鎖比較の式、既定引数は、準備済みのXMLの索引にはoccurrenceとして含まれない。これらを選ぶPointcutには、選ぶ種類の組合せごとに専用のXMLの索引を使う。`select_joinpoints` と `explain_selection` は、その組合せが最初に選ばれたときにcontextの中で索引を作り、contextを捨てるまで使い回す。選ばれない組合せの索引は作らない。この索引は問合せの結果ではないので、`selection_cache_stats` の回数に含めず、`clear_selection_cache!` と `query_cache_capacity` の対象にもならない。索引のメモリはcontextを捨てるまで組合せごとに保持する。専用の索引への問合せの結果は、その索引のXMLノードを指すため、contextには保持せず、呼出しごとの別のキャッシュに置く。これらを選ぶAspectを渡した `preview_weave` は、呼出しごとに入力の索引を作り直し、専用の索引をcontextに保持しない。

```julia
using AspectWeaver

input = :(identity(1) + identity(2))
pc = PC(:call_function; pattern=:identity)
context = prepare_inspection_context(input)
first = select_joinpoints(context, pc)
again = select_joinpoints(context, pc)
stats = selection_cache_stats(context)
@assert stats == (entries=1, result_slots=2, hits=1, misses=1)
println(stats)

clear_selection_cache!(context)
@assert selection_cache_stats(context) == (entries=0, result_slots=0, hits=0, misses=0)
after = select_joinpoints(context, pc)
@assert [o.id for o in after.occurrences] == [o.id for o in first.occurrences]
@assert length(first.occurrences) == 2

bounded = prepare_inspection_context(input; query_cache_capacity=0)
@assert length(select_joinpoints(bounded, pc).occurrences) == 2
@assert selection_cache_stats(bounded).entries == 0
```

```text
(entries = 1, result_slots = 2, hits = 1, misses = 1)
```

## 前処理で読んだファイルを調べる

`included_files(x)` は、前処理がリテラルの `include` で読んだファイルを、読んだ順の `Vector{IncludedFile}` で返す。`x` には `InspectionContext`、`SelectionResult`、`SupportInspection`、`CompactSupportInspection`、`CountSupportInspection` を渡せる。`SelectionResult`、`SupportInspection`、`CompactSupportInspection`、`CountSupportInspection` は同じ一覧をフィールド `included_files` にも持つ。返す配列はコピーなので、変更しても結果やcontextには影響しない。contextでは作成時に1回読んだファイルの一覧を返し、そのcontextの選択と `preview_weave(context, ...)` は同じ一覧を使う。

`IncludedFile` は次のフィールドを持つ。

| フィールド | 内容 |
| :--- | :--- |
| `path` | 読んだファイルの正規化した絶対パス |
| `from` | `include` を書いたファイル。前処理が読んだファイルならその `path`、入力ASTに直接書いた `include` なら直前の行情報のファイル名をそのまま返す。行情報がなければ `nothing` |
| `line` | `include` を書いた行。直前の行情報の行番号で、行情報がなければ `nothing` |
| `mode` | `:static` はファイルの最上位などの文の位置で、ファイルの文をその場に展開した。`:runtime` は関数本体など文でない位置で、織り込んだ文を実行時にmoduleのglobal scopeで評価する。どちらも織込みの対象になる |

各ファイルは、そのファイルがincludeするファイルより前に並ぶ。同じファイルを2回includeすると2件になる。quoteの中の `include` は読まないので含まない。`inspect_support` の準備が失敗した場合は、失敗までに読んだファイルを返す。

```julia
using AspectWeaver

mktempdir() do dir
    write(joinpath(dir, "child.jl"), "identity(2)
")
    main = joinpath(dir, "main.jl")
    source = "include(\"child.jl\")
load() = include(\"child.jl\")
"
    input = Meta.parseall(source; filename=main)
    context = prepare_inspection_context(input; dir=dir)
    files = included_files(context)
    @assert [file.mode for file in files] == [:static, :runtime]
    @assert all(file -> file.path == joinpath(dir, "child.jl"), files)
    @assert [(file.from, file.line) for file in files] == [(main, 1), (main, 2)]
    result = select_joinpoints(context, PC(:call_function; pattern=:identity))
    @assert result.included_files == files
    println([(basename(file.path), file.line, file.mode) for file in files])
end
```

```text
[("child.jl", 1, :static), ("child.jl", 2, :runtime)]
```

## 調査時にも起こる副作用

`inspect_support` とcontextの作成は前処理を実行し、リテラルの `include` のファイルを読み込む。`@attr` の内側のマクロは展開しない。そのため、ファイル読込みの副作用を避ける用途には使えない。`preview_weave(context, ...)` はgeneratorも実行する。APIごとの違いは[調査APIが実行する処理](debugging.md#調査APIが実行する処理)を参照。

## Pointcut DSLをケースで検査する

`check_pointcut_cases(dsl, cases; dir=pwd(), strict=true, expand_dot_macro=false, limits=PointcutDSLLimits())` は、DSLを `parse_pointcut(dsl; limits)` で1回読み、各ソースの静的な選択件数を期待値と比べる。各ケースは `name`、`source`、`expected_count` を必須とするNamedTupleであり、任意の `filename` を指定できる。

```julia
using AspectWeaver
result = check_pointcut_cases("PC(:call_function; pattern=:identity)", [
    (name="positive", source="identity(1)", expected_count=1),
    (name="negative", source="other(1)", expected_count=0),
])
@assert result.passed && result.completed
@assert [row.actual_count for row in result.cases] == [1, 0]
```

`name` は空でない文字列である。`source` と `filename` も文字列であり、`AbstractString` は `String` に変換される。`filename` の既定値は `"none"` である。`expected_count` は0以上かつ `Int` の範囲内の整数であり、`Bool` は受け付けない。未知のフィールド、必須フィールドの欠落、型の不備は、ソースの前処理より前に固定文面の `ArgumentError` になる。`dir` は文字列、`strict` と `expand_dot_macro` は `Bool`、`limits` は `PointcutDSLLimits` で指定する。検査前に全ケースの値をコピーし、呼出し側の入力を変更しない。同じ名前を複数回使える。結果の `case_index` は1から始まる入力順の番号である。

結果は通常のNamedTupleであり、次のフィールドを持つ。

| フィールド | 内容 |
| :--- | :--- |
| `passed` | 全ケースで全段階が成功し、実際の件数が期待値と一致したか |
| `completed` | 検証済みの全ケースに結果行を作れたか。ケースの失敗があっても `true` |
| `pointcut_status` | DSLを読めたとき `"success"`、失敗時は `"error"` |
| `status` | `"success"`、`"case_failure"`、`"pointcut_parse_error"` |
| `static_only` | 常に `true` |
| `cases` | 入力順のケース結果のベクトル |

各行には `case_index`、`name`、`filename`、`expected_count`、`actual_count`、`guarded_count`、`passed`、`static_only=true`、`status`、`stages`、`diagnostics_count` がある。`status` は成功時の `"success"`、件数不一致の `"count_mismatch"`、段階の失敗時の `"stage_error"` である。`stages` は `parsing`、`preparation`、`indexing`、`selection` のNamedTupleで、各値は `"success"`、`"error"`、`"not_run"` のいずれかとなる。件数が得られない失敗では `actual_count` と `guarded_count` は `nothing` となり、成功して0件の場合と区別できる。`diagnostics_count` はソースの解析成功後の診断数であり、解析失敗時は `nothing` である。

DSLが不正なら `completed=false`、`status="pointcut_parse_error"` となり、`cases` は空になる。空のケース一覧でもDSLを読み、成功すれば `passed=true`、`completed=true` となる。通常の段階の失敗後も次のケースへ進む。プロセス制御や資源不足など、既存の検査APIが致命的と扱う例外は送出される。結果にはDSL、ソース、AST、例外、メッセージ、診断の内容を含めない。既存の `report_data` と `report_json` のスキーマは変わらない。

### DSLの読取りに上限を掛ける

`limits` に `PointcutDSLLimits` を渡すと、DSLの読取りだけにその上限を使う。省略したときの既定値は `PointcutDSLLimits()` であり、省略した呼出しは従来と同じ結果を返す。上限は `parse_pointcut(dsl; limits)` と同じく、DSLを読めるかどうかを決める。`max_bytes` はDSLの文字数ではなくUTF-8のバイト数で数える。上限で拒否されたDSLは、不正なDSLと同じく `pointcut_parse_error` の結果（`completed=false`、空の `cases`）になり、ケースのソースは前処理しない。上限はケースのソース、件数、期待位置には掛からない。`limits` が `PointcutDSLLimits` でなければ、固定文面の `ArgumentError` になる。上限は呼出しごとに有効であり、次の呼出しには残らない。

### 期待する位置を確かめる

件数が同じでも別の箇所を選んでいる場合を見分けたいときは、ケースに任意の `expected_positions` を加える。値は整数タプルのベクトルで、要素数は `expected_count` と同じにする。

```julia
using AspectWeaver
dsl = "PC(:call_function; pattern=:save)"
report = inspect_support_source("save(1); unsafe(2)", [parse_pointcut(dsl)]; detail=:compact)
positions = [o.location.position for o in only(report.support.selections).occurrences]
result = check_pointcut_cases(dsl, [
    (name="save", source="save(1); unsafe(2)", expected_count=1, expected_positions=positions),
])
@assert result.passed
```

`expected_positions` を持つケースは `detail=:compact` で調べる。選ばれた発生箇所の `location.position` を集め、件数が一致し、かつ位置の集合が順序によらず等しいときだけ成功する。持たないケースは従来どおり `detail=:counts` を使い、行のフィールドも変わらない。

位置は、そのケースのソースを前処理した後のASTにおける経路である。ソースの行番号ではなく、版どうしの対応づけでも、実行時条件の結果でもない。期待値は、同じ前処理を行う `inspect_support_source(...; detail=:compact)` の結果から取る。手で数えた値は、`include` の展開、`@attr`、`@.` の展開でずれる。

形式の誤り（ベクトルでない、タプルでない要素、整数でない要素、`Bool`、`Int` の範囲外）、重複、`expected_count` と異なる長さは、前処理より前に固定文面の `ArgumentError` になる。呼出し側の値を `show` することはない。

位置を持つ行には、通常のフィールドに加えて `expected_positions`、`actual_positions`、`missing_positions`、`unexpected_positions` がある。いずれも整数タプルのベクトルで、整列して返す。選択に失敗した行では `actual_positions`、`missing_positions`、`unexpected_positions` は `nothing` であり、成功して0件の場合と区別できる。件数が一致して位置だけ異なる場合の `status` は `"position_mismatch"` である。異なる発生箇所が同じASTの位置を共有することがあり、その場合は実際の位置が重複して返るため、期待値と一致しない。行にはタプルと件数だけを入れ、ソースやASTは含めない。`guarded_count` は従来どおり実行時条件を持つ静的候補の数であり、位置の判定とは別である。

各ケースには `inspect_support_source(...; detail=:counts)` の前処理と選択を使う。リテラルの裸の `include` は、関数内のものも含めて `dir` を基準に再帰的にファイルを読む。`dir` は読み取りを閉じ込める境界ではないため、信頼できるソースを渡す。`@attr` と、明示的に有効にした `@.` を処理する。任意のマクロ展開、ソース本体の実行、AdviceやIntroductionの生成器の呼出しは行わない。`guarded_count` は実行時条件のある静的候補数であり、条件の実行結果ではない。

既定の `strict=true` では未対応構文を失敗として扱う。`strict=false` を指定すると、既存の検査APIと同じ部分的な選択と診断を保つ。この場合、`passed=true` でも言語構文を完全に扱えたことは保証しない。`diagnostics_count` も確認する。

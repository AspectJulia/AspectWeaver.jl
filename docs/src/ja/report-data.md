# CIやエディタ向けのデータに変換する

[English](../en/report-data.md)

`report_data(result)` は、調査と診断の結果を版番号付きの単純な値に変換する。CIやエディタの拡張が結果を保存・比較するために使う。変換結果はNamedTuple、`Dict{String, Int}`、Vector、`String`、`Int`、`Bool`、`nothing` だけで構成し、Juliaの型、Symbol、例外オブジェクト、ASTを含まない。Symbolと型は文字列、AST位置は `Vector{Int}` になる。

```julia
using AspectWeaver

input = Meta.parseall("identity(1)"; filename="app.jl")
pc = PC(:call_function; pattern=:identity)
aspect = Aspect(pc & RuntimeIf(:enabled), @AdviceBefore(jp -> :(() -> nothing)); name=:trace)
preview = preview_weave(input, [aspect]; call_scope=:complete)
data = report_data(preview; aspects=[aspect])
@assert data.schema_version == 2
@assert data.runtime_validation == "not_run"
selection = only(data.aspects)
@assert selection.aspect_name == "trace"
occurrence = only(selection.occurrences)
@assert occurrence.runtime_guarded
println((data.summary.selected_count, data.summary.applied_count, data.summary.kinds))
println(occurrence.location)
println(only(data.diagnostics).code)

support = report_data(inspect_support(:(identity(1)), [@PointcutXPath("//*["), pc]))
@assert support.status == "error"
@assert support.selections[1].selected_count === nothing
println([s.status for s in support.selections])
```

```text
(1, 1, Dict("matched" => 1))
(file = "app.jl", line = 1, position = [2], attributes = String[])
matched
["error", "success"]
```

`report_data` は保存済みの結果を読むだけで、前処理、generator、変換後のコードを実行しない。JSONに書き出すには[`report_json`](#JSONに書き出す)を使う。値は単純な型だけなので、JSON3.jlやJSON.jlなどのJSONライブラリでもそのまま書き出せる。

## 版と共通のフィールド

静的な調査・診断レポートの `schema_version` は `2` である。フィールドの削除・改名・意味の変更を行う場合は版番号を上げる。版2は、版1のフィールドとその値を変えずに、[版2で足したフィールド](#版2で足したフィールド)を加えた版である。読む側は `schema_version` で版を区別し、未知のフィールドを無視する。

| フィールド | 内容 |
| :--- | :--- |
| `schema_version` | 版番号。現在は `2` |
| `report` | 元の結果の種類。`"selection"`、`"support"`、`"preview"`、`"diagnostics"` のいずれか |
| `selection_scope` | 常に `"static_candidates"`。選択は変換時の静的な候補である |
| `runtime_validation` | 常に `"not_run"`。`RuntimeIf`、`RuntimeArgs`、`RuntimeTarget`、`CFlow` などの実行時の条件は評価していない |

## 受け付ける結果と変換後のフィールド

| 元の結果 | 共通以外のフィールド |
| :--- | :--- |
| `SelectionResult` | `generators_ran`（`false`）、`status`（`"success"`）、`selected_count`、`occurrences`、`diagnostics`、`included_files`、`outer_constraints` |
| `SupportInspection`、`CompactSupportInspection`、`CountSupportInspection` | `generators_ran`（`false`）、`status`、`stages`、`selections`、`diagnostics`、`included_files`、`detail`。`CompactSupportInspection` は同じ引数の `SupportInspection` と同じ値になる |
| `SourceSupportInspection` | `report_data(report.support)` のフィールドと、`parsing`、`incomplete` |
| `WeavePreview` | `detail`、`generators_ran`（`true`）、`program_evaluated`（`false`）、`status`（`"success"`）、`changed`、`summary`、`aspects`、`plans`、`cflow_entries`、`diagnostics`、`introduction_constructors` |
| `AbstractVector{WeaveDiagnostic}` | `summary`、`diagnostics` |

`SupportInspection` の `status` は、準備、index作成、すべての選択が成功した場合に `"success"`、それ以外は `"error"` である。`stages` は `preparation` と `indexing` を持ち、各工程は `status`（`"success"`、`"error"`、`"not_run"`）と `failure` を持つ。`selections` の各要素は `selector_index`、`status`、`failure`、`selected_count`、`occurrences` を持つ。実行しなかった選択と失敗した選択の `selected_count` と `occurrences` は `nothing` で、0件と区別する。準備済みASTは変換しない。選択ごとの診断は上位の `diagnostics` と同じなので繰り返さない。

`WeavePreview` の `aspects` の各要素は `aspect_index`、`registration_index`、`aspect_name`、`selected_count`、`applied_count`、`occurrences` を持つ。`applied_count` は同じAspectの `matched` と `no_match` の診断の適用件数の和である。`summary` は `summarize_diagnostics` と同じ `selected_count`、`applied_count`、`issue_count` と、種類名を文字列のキーにした `kinds` を持つ。ASTは変換しないため、生成コードは `render_preview` または `preview.after` で確認する。

`plans` の各要素は `aspect_index`、`registration_index`、`aspect_name`、`occurrence_id`、`status`（`"planned"` など）、`diagnostic` を持つ。`cflow_entries` の各要素は `aspect_index`、`registration_index`、`aspect_name`、`condition`（`"CFlow"` または `"CFlowBelow"`）、`propagate_tasks`、`entry`（`id`、`path`、`kind`、`expression_type`、`location`）、`status`（`"applied"` または `"rejected"`）、`diagnostic` を持つ。`diagnostic` は同じreportの `diagnostics` の番号（1から数える）である。`"full"` 以外では両方とも `nothing` になる。

`detail` はpreviewの[保存する項目](debugging.md#保存する項目を減らす)のモードで、`"full"`、`"generated"`、`"summary"` のいずれかである。previewが保存しない項目は `nothing` になり、フィールドそのものは残る。`"generated"` と `"summary"` では `changed` が、`"generated"` では `aspects` も `nothing` になる。`"summary"` の `aspects` は `preview.summary.aspects` から作り、各要素は `aspect_index`、`registration_index`、`aspect_name`、`selected_count`、`applied_count`、`issue_count` を持ち、`occurrences` は `nothing` である。`selected_count` は診断の選択件数の和で、occurrenceの数ではない。`summary` と `diagnostics` はどのモードでも同じ値になる。

Aspect名は結果に保存されていない。`WeavePreview` と診断の配列では、previewやweaveに渡したAspectの配列または設定snapshotを `aspects` keywordに渡すと、`aspect_index` から `aspect_name` を埋める。名前のないAspectと、`aspects` を省略した場合は `nothing` になる。`aspect_index` が渡した列の範囲外なら `ArgumentError` になる。

## 版2で足したフィールド

版2は、次のフィールドを版1のフィールドの後ろに足した。版1のフィールドの名前・順・値は変わらない。各値は、表のAPIが返す値を上の規則で単純な値に変換したものである。

| 足した場所 | フィールド | 内容 |
| :--- | :--- | :--- |
| `SelectionResult` のreport | `included_files` | `included_files(result)` の各ファイル |
| `SelectionResult` のreport | `outer_constraints` | `outer_constraints(result)` の各制約 |
| 部分対応の検査のreport | `included_files` | `included_files(report)` の各ファイル |
| 部分対応の検査のreport | `detail` | `"full"` または `"counts"`。`SupportInspection` と `CompactSupportInspection` は `"full"`、`CountSupportInspection` は `"counts"` |
| `selections` の各要素 | `guarded_count` | 実行時の条件にも依存するoccurrenceの件数。`length(result.guarded)` と `CountSupportSelection` の `guarded_count` に等しい。`selected_count` が `nothing` の選択では `nothing` |
| `selections` の各要素 | `outer_constraints` | その選択の `outer_constraints`。結果のない選択と `detail` が `"counts"` の選択では `nothing` |
| `SourceSupportInspection` のreport | `parsing` | 解析の工程。ほかの工程と同じく `status` と `failure` を持つ |
| `SourceSupportInspection` のreport | `incomplete` | `report.incomplete`。未完のソースの場合に `true` |
| `WeavePreview` のreport | `introduction_constructors` | `preview.introduction_constructors` の各計画。`detail` が `"full"` 以外の場合は `nothing` |

| 値 | フィールド |
| :--- | :--- |
| 読んだファイル | `path`、`from`、`line`、`mode`（`"static"` または `"runtime"`） |
| 外側の制約 | `occurrence_id`、`position`（`Vector{Int}`）、`outer`（`"@view"`、`"flatten"`、`"broadcast"` など）、`required`（headの名前）、`transformation`（`"wrap"`、`"flatten_call"`、`"collect_typed"`）、`supported`、`message`、`remedy`（対応する位置では `nothing`） |
| 導入のconstructor | `registration_index`、`target`（moduleのpathと構造体名の文字列の配列）、`kind`（`"original_arity"` または `"introduced"`）、`signature`（signatureの構文の文字列）、`calls`（呼出しの構文の文字列。ない場合は `nothing`）、`keys`、`guarded`、`status`（`"planned"`、`"planned_unchecked"`、`"omitted_source"`） |

`SourceSupportInspection` のreportは、`parsing` と `incomplete` を除けば `report_data(report.support)` と同じで、`report` は `"support"` である。解析に失敗した場合は後の工程がすべて `"not_run"` なので、`status` は `"error"` になる。`CountSupportInspection` のreportでは、`selected_count` が `occurrence_count` と同じ値になり、`occurrences` は `nothing` である。同じ引数の既定の結果とは、`detail`、`occurrences`、`outer_constraints` だけが違う。

版1との違いは次のとおりである。

- `schema_version` が `2` である。
- 上の表のフィールドがある。
- `CountSupportInspection` と `SourceSupportInspection` を受け付ける。版1では `MethodError` になった。

`explain_selection` の結果はフィールドを足していないので、その `schema_version` は `1` のままである。

```julia
using AspectWeaver

input = :(y = Base.@view A[1:2])
pc = @PointcutReference(:A)
data = report_data(select_joinpoints(input, pc))
println(only(data.outer_constraints).outer)
support = report_data(inspect_support(input, [pc]; detail=:counts))
println((support.detail, only(support.selections).selected_count, isempty(support.included_files)))
source = report_data(inspect_support_source("f(", [pc]))
println((source.parsing.status, source.incomplete))
```

```text
@view
("counts", 1, true)
("error", true)
```

## occurrence・位置・診断

| 値 | フィールド |
| :--- | :--- |
| occurrence | `id`、`path`、`kind`、`expression_type`（型の名前の文字列）、`location`、`runtime_guarded` |
| 位置 | `file`、`line`（不明な場合は `nothing`）、`position`（`selection_input` 内の子番号の配列）、`attributes` |
| 診断 | `code`（診断の種類）、`aspect_index`、`aspect_name`、`selected_count`、`applied_count`、`advices`、`locations`、`message`、`exception_type`（例外がない場合は `nothing`） |
| 失敗 | `stage`、`selector_index`、`exception_type`、`message`、`location`（不明な場合は `nothing`） |

`runtime_guarded` が `true` のoccurrenceでは、Adviceが実際に動くかどうかは実行時の条件で決まる。`id` と `position` の意味は[選択と前後比較](debugging.md#選択と前後比較)と同じで、別の呼出し間の安定IDとして使わない。`message` は表示用の文字列で、内容は版番号の対象に含まない。診断の `backtrace` と `message_fallback` は版2のreportに含めない。backtraceは実行環境ごとにフレームとpathが変わり、同じ入力のreportを比べられなくなるためである。

## JSONに書き出す

`report_json(io, result; aspects=nothing)` は `report_data(result; aspects)` の値をRFC 8259のJSONとして `io` に書く。`report_json(result; aspects=nothing)` は同じJSONを文字列で返す。新しい依存パッケージを使わず、空白と末尾の改行を含まない1行のJSONを書く。変換に失敗した場合は `io` に何も書かない。

```julia
using AspectWeaver

println(report_json(WeaveDiagnostic[]))
```

```text
{"schema_version":2,"report":"diagnostics","selection_scope":"static_candidates","runtime_validation":"not_run","summary":{"selected_count":0,"applied_count":0,"issue_count":0,"kinds":{}},"diagnostics":[]}
```

| Juliaの値 | JSON |
| :--- | :--- |
| `nothing` | `null` |
| `Bool` | `true`、`false` |
| `Integer` | 10進の整数 |
| 有限の `Float16`、`Float32`、`Float64` | Juliaの最短で読み戻せる表記。指数は `e` で書く（`1.0e-5`） |
| `NaN`、`Inf`、`-Inf` | JSONに表せないため `ArgumentError` |
| 文字列、Symbol | 文字列。`"` と `\` は `\"` と `\\`、U+0000からU+001Fの制御文字は小文字の `\u00XX` にし、それ以外（非ASCIIを含む）はUTF-8のまま書く。UTF-8として正しくない文字列は `ArgumentError` |
| NamedTuple | オブジェクト。フィールドの順を保つ |
| `AbstractDict` | オブジェクト。キーは文字列かSymbolに限り、キーの文字列の順に並べる。文字列にすると同じになるキーは `ArgumentError` |
| Vector、Tuple | 配列 |
| その他の値 | `ArgumentError` |

`report_data` の値は整数・文字列・`Dict{String, Int}` だけを使うため、浮動小数点数と例外になる値は現れない。キーの順はNamedTupleの順と `kinds` のキーの順で決まり、同じ結果からは同じ文字列になる。

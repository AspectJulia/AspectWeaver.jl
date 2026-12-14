# 変換結果の診断

[English](../en/diagnostics.md)

診断は、各Aspectが選んだ位置の数、Adviceを適用した位置の数、適用できなかった理由を記録する。Pointcutが意図した位置を選んだかを確かめるときと、未対応の構文で織込みが止まった原因を調べるときに使う。

`diagnostics = WeaveDiagnostic[]` を作り、`weave(expr, aspects; diagnostics)` へ渡すと、その配列に構造化した結果を追記する。生成コード全文のログは不要。次の例では、1番目のAspectが2か所を選び、2番目のAspectはどこも選ばない。

```julia
using AspectWeaver

code = quote
    load(x) = x
    load(1)
    load(2)
end
before = @AdviceBefore(jp -> :(() -> nothing))
aspects = [
    Aspect(@PointcutCallFunction(:load), before),
    Aspect(@PointcutCallFunction(:save), before)
]
diagnostics = WeaveDiagnostic[]
weave(code, aspects; diagnostics)
@assert [(d.aspect_index, d.kind, d.selected_count, d.applied_count) for d in diagnostics] ==
        [(1, :matched, 2, 2), (2, :no_match, 0, 0)]
```

選択箇所と織込み前後をまとめて確認する場合は `preview_weave`、保存した診断の件数をまとめる場合は `summarize_diagnostics` を使う。[選択と前後比較](debugging.md#選択と前後比較)に実例と集計の範囲がある。

各レコード `WeaveDiagnostic` は次のフィールドを持つ。

| フィールド | 内容 |
| :--- | :--- |
| `kind` | `:matched`、`:no_match`、`:unsupported`、`:invalid_input`、`:internal_error`、`:output_limit`（[出力の大きさの上限](#出力の大きさの上限)）のいずれか |
| `aspect_index` | 渡した列での1始まりの番号。全体のエラーでは `nothing` |
| `selected_count` | XPathで選択したノードの件数 |
| `applied_count` | 未対応箇所を除いた適用予定の件数。[動的条件](pointcuts.md#実行時の条件)で実行時に抑止した回数と、cflowの入口の織込みは数えない |
| `advices` | Adviceの種類 |
| `locations` | `JoinPointLocation` の列。各要素は `position`（前処理後のAST内の子番号tuple）、`file`、`line`、`attributes` を持つ |
| `message` | 内容の説明 |
| `exception` | 元の例外。位置を付加した未対応例外では、その例外 |
| `backtrace` | generatorの内部の例外では、generatorの呼出しを捕捉した箇所で取った `catch_backtrace()`。ほかの記録では `nothing` |
| `message_fallback` | 例外の `showerror` が失敗し、`message`（未対応例外ではその中の元の例外の部分）が例外の型を示す代替の文言である場合に `true` |

後続のgeneratorなどが失敗した場合、先行する `:matched` は変換の成功を保証しない。行番号を持たない手作りのASTでは `file` と `line` が `nothing` になる。出力から行番号を除く設定でも、診断は入力の行番号を使う。

既定は `AspConfig(strict=true)` で、`weave(...; strict=false)` または `AspConfig(strict=false)` で寛容モードに切り替える。strictでは、検出した未対応構文（WithArgs付きのbroadcast呼出し、`@generated` 関数へのAroundなど）を `ArgumentError` にし、位置情報の範囲はエラーの種類による。寛容モードでは、その箇所のAdviceを省略して元コードを保ち、診断を残す。配列を渡さなければ警告ログを出す。対応する子や他の箇所のAdviceは適用する。次の場合は寛容モードでも停止する。

- 不正なXPath、入力型、objectへのBeforeなどの不正入力。generatorの引数の個数や返す型の違反も不正入力として扱う
- generator内部の例外。`:internal_error` として記録し、同じ例外を再送出する。例外の型は変えない。Introductionのgeneratorの引数・返す型の違反と、衝突・不正なfieldの誤りも `:internal_error` として、位置なしで記録する

`weave` でgeneratorが失敗した場合（引数・返す型の違反と内部の例外）の診断は、`aspect_index` にそのAspectの番号、`advices` に失敗したAdviceの種類（`:before` など）1件、`locations` に対象の位置1件を持つ。メッセージとログにも同じAspectと位置を示す（[式の追加とAdviceの合成](advices.md#式の追加とAdviceの合成)）。

generatorの内部の例外の診断は、`backtrace` にその例外のbacktraceを持つ。`stacktrace(d.backtrace)` でフレームの一覧に、`Base.show_backtrace(stdout, d.backtrace)` で表示にできる。backtraceは失敗した時だけ取り、generatorを再実行せず、例外もコピーしない。`report_data` と `report_json` の診断には含めない。

## callの評価順を確定できない場合

WithArgs付きAdvice、Around、動的な条件、制御フローの入口が必要とするcalleeと引数の確定順を保存できない場合は、`:unsupported` を記録する。strictでは、対象の呼出し、理由と回避策を示す `ArgumentError` を送出する。寛容モードでは、その呼出しへのこれらのAdviceと制御フローの入口を省略し、呼出しを元のまま保って位置付きの診断を残す。同じ呼出しへの引数のないBeforeなどのAdviceと、他の箇所のAdviceは適用する。

生成Adviceのcapture監査がgeneratorの返したコードを拒否した場合も、`:unsupported` を記録する。strictでは、構造化した `JoinPointLocation` を持たない `ArgumentError` を送出する。メッセージ内の対象式、理由と回避策から調べる。寛容モードでは、そのAspectがその呼出しへ織り込むAdviceをすべて省略し、`aspect_index` と位置1件を持つ診断を残す。拒否したAdviceのgeneratorも1回だけ呼ぶ。同じ呼出しへの他のAspectのAdviceと、他の箇所のAdviceは適用する。

次の断片では `identity(x)` の外側の束縛を確認できない。選択自体は可能だが、引数を確定するAdviceは織り込めない。strictでは停止し、寛容モードでは呼出しを元のまま残す。

```julia
using AspectWeaver

input = :(identity(x))
pc = @PointcutCallFunction(:identity)
aspect = Aspect(pc, @AdviceBeforeWithArgs(jp -> :((args, info) -> 0)))
@assert length(select_joinpoints(input, pc).occurrences) == 1
failure = try
    weave(input, [aspect])
    nothing
catch err
    err
end
@assert failure isa ArgumentError
records = WeaveDiagnostic[]
kept = weave(input, [aspect]; strict=false, diagnostics=records)
owner = Module(gensym(:KeptCall))
Core.eval(owner, :(x = 3))
@assert Core.eval(owner, kept) == 3
@assert any(d -> d.kind == :unsupported &&
    occursin("call_scope=:complete", d.message) && length(d.locations) == 1, records)
println([d.kind for d in records])

complete = quote
    function work(x)
        identity(x)
    end
    work(3)
end
output = weave(complete, [aspect]; call_scope=:complete)
@assert Core.eval(Module(gensym(:RecoveredCall)), output) == 3
```

```text
[:unsupported, :matched]
```

回避するには、[完全入力の条件](weave.md#call-Adviceへ渡す入力の範囲)を満たすプログラムを渡して `call_scope=:complete` を指定するか、リテラル引数や、引数より先に値として確定するcallee式など、断片で許可される形に書き換える。同じ断片に指定を加えるだけでは、省略した外側の束縛や後からのcaptureを保証できない。

## 選択件数の契約

選択が0件でも `weave` は `:no_match` を記録して続けるので、改名でAspectが何も選ばなくなっても、Pointcutが広すぎて多く選んでも、変換は成功する。名前付きのAspect（`Aspect(...; name)`）について、静的に選ぶoccurrenceの件数を `expect_matches` で宣言すると、外れた場合に変換結果を返さない。例えば `expect_matches=Dict(:audit_save => 1, :trace => 1:10)` と指定する。

- 値は `name => 件数` の組の `Dict`、配列またはtuple。件数は0以上の整数（その件数ちょうど）か、空でない0以上の整数の範囲（`1:10` など）で指定する。
- 数えるのは診断の `selected_count` と同じ、Pointcutが静的に選んだoccurrenceの件数である。[動的条件](pointcuts.md#実行時の条件)が実行時に通す回数、CFlowの入口の織込み、`applied_count` は数えない。寛容モードで省略した箇所も選択には数える。
- 全Aspectの選択とCFlowの入口が決まった後、通常のAdviceのgeneratorを動かす前に検査する。外れたAspectの名前、期待、実際の件数を示す `ArgumentError` を送出し、`diagnostics` には `:invalid_input` を1件記録する。外れたAspectが1つならその `aspect_index` を持ち、複数なら `nothing` で、メッセージにすべてを並べる。`strict=false` でも送出する。
- Introductionはこの検査より前に適用し、そのgeneratorも先に動く。違反時にIntroductionのgeneratorの実行を取り消す保証はしない。
- 存在しない名前、同じ名前の重複、上記以外の値は、前処理の前に `ArgumentError` とし、`:invalid_input` を記録する。名前のないAspectには指定できない。
- 指定しない（既定の `nothing`）場合、動作と生成コードは以前と同じである。
- 指定できるのは `weave` と `preview_weave`（`try_preview_weave` を含む）に、Aspectの列、設定snapshot（`AspectConfiguration`）またはbundle（`AspectBundle`）を渡す場合である。snapshotでは、その `aspects` にあるAspectの名前で指定する。bundleでは、bundleから作るsnapshotにある完全修飾名（ownerが `Provider` でkeyが `audit_save` なら `Symbol("Provider.audit_save")`）で指定する。keyだけの `:audit_save` は知らない名前の誤りになり、その文言は対応する完全修飾名を示す。`InspectionContext` を渡す `preview_weave`、`include_weaved`、`setupasp` と登録した変換関数は対象外である。

```julia
using AspectWeaver

input = quote
    save(x) = x
    save(1)
end
audit = Aspect(@PointcutCallFunction(:save), @AdviceBefore(jp -> :(() -> nothing));
    name=:audit_save)
output = weave(input, [audit]; expect_matches=Dict(:audit_save => 1))
@assert Core.eval(Module(gensym(:ExpectedSave)), output) == 1

renamed = :(store(1))
failure = try
    weave(renamed, [audit]; strict=false, expect_matches=Dict(:audit_save => 1))
    nothing
catch err
    err
end
@assert failure isa ArgumentError
println(failure.msg)
```

```text
expect_matches not met: Aspect :audit_save selected 0 occurrences, expected 1
```

## 出力の大きさの上限

条件付きの `@AdviceRewrite` を同じ位置に重ねると、生成コードは1層ごとにおよそ2倍になる（[実行時の条件](pointcuts.md#実行時の条件)）。大きな関数では、生成、表示、compileが重くなる。`max_output_nodes` に正の整数を指定すると、生成コードの大きさの上限を宣言できる。上限を超えた場合は変換結果を返さない。例えば `weave(expr, aspects; max_output_nodes=200_000)` と指定する。

- 数えるのは、構文木に現れる `Expr` の出現の数である。同じ `Expr` のobjectを複数の位置に置いた場合は、位置ごとに数える。`Expr` の引数と `QuoteNode` の中を数え、`:line` の行情報は数えない。
- 各位置では、Adviceの層を内側から組み立てるたびに、その層までのコードを数える。条件付きの `@AdviceRewrite` の層では、置換後と元の式の両方の分岐と、層が足したコードの合計になる。上限を超えた層で止めるので、外側の層の `@AdviceRewrite` のgeneratorは動かない。最後に、返す出力の全体も数える。どちらも上限を超えた時点で数えるのをやめる。
- 層のコードを数えるときは、その根にある `:block` と `:toplevel` を数えない。最上位の文はこれらを展開して返すためである。出力の全体が上限内なら、外側の層や外側の位置の `@AdviceRewrite` がコードを小さくする場合を除き、層の検査でも超えない。コードを小さくする場合でも、内側の層で超えれば拒む。
- generatorを動かす前に、大きさを見積もって拒むことはしない。generatorはコードを小さくすることもあるためである。上限がない場合と同じく各generatorを1回だけ動かし、置換後の大きさを数える。上限を超えて止めた場合も、既に動いたgeneratorの割当や副作用は取り消さない。
- 超えると、`strict=false` でもAdviceを省略せずに `ArgumentError` を送出し、`diagnostics` に `:output_limit` を1件記録する。層で超えた場合、メッセージは上限、層の番号（外側の層を1とする）と層の数、Aspectの番号と名前、ASTの位置、ソースの位置、数えた件数を示す。記録は、そのAspectの `aspect_index`、その層のAdviceの種類の `advices`、位置1件の `locations` を持つ。出力の全体で超えた場合は、`aspect_index` が `nothing`、`locations` が空になる。数えた件数は、数えるのをやめた時点の値で、上限より1大きい。
- `@generated` 関数への生成Adviceは層ごとには数えず、出力の全体で数える。
- 1回の検査でたどる `Expr` は上限より1多い数までである。上限内なら、層ごとにその層までのコードを、最後に出力の全体をたどる。
- 0以下の整数、`Bool`、整数でない値は、前処理の前に `ArgumentError` とし、`:invalid_input` を記録する。
- 指定しない（既定の `nothing`）場合、動作と生成コードは以前と同じである。
- 指定できるのは `weave` と `preview_weave`（`try_preview_weave` を含む）に、Aspectの列、設定snapshot（`AspectConfiguration`）またはbundle（`AspectBundle`）を渡す場合である。上限を超えると、`try_preview_weave` は段階 `:weave` の `PreviewFailure` を返す。`InspectionContext` を渡す `preview_weave`、`include_weaved`、`setupasp` と登録した変換関数は対象外である。

次の例では、2層の出力は上限内に収まる。4層では、外側から2番目の層で上限を超え、その外側の層のgeneratorは動かない。

```julia
using AspectWeaver

input = quote
    enabled(_) = true
    work(x) = x
    work(1)
end
calls = @PointcutCallFunction(:work) & RuntimeIf(:enabled)
steps = [Aspect(calls, @AdviceRewrite((jp, ex) -> :($ex + $i)); name=Symbol(:step, i))
    for i in 1:4]
output = weave(input, steps[3:4]; max_output_nodes=1_000)
@assert Core.eval(Module(gensym(:Bounded)), output) == 8

records = WeaveDiagnostic[]
failure = try
    weave(input, steps; strict=false, diagnostics=records, max_output_nodes=60)
    nothing
catch err
    err
end
@assert failure isa ArgumentError
limit = last(records)
@assert limit.kind == :output_limit && limit.exception === failure
@assert startswith(failure.msg, "max_output_nodes = 60 exceeded: the code of layer 2 of 4")
println((limit.aspect_index, limit.advices, length(limit.locations)))
```

```text
(2, [:around], 1)
```

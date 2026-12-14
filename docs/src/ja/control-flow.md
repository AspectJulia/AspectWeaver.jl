# 終了時のAdvice

[English](../en/control-flow.md)

終了時のAdviceは、対象の処理が終わった後に働くAdviceである。AfterReturningは正常終了の値を、AfterThrowingは送出された例外を受け取り、Afterは正常終了と例外のどちらでも働く。AfterCompletionはこれらを処理した後の最終状態を受け取る。基本の書き方と例は[generatorとコールバック](advices.md#generatorとコールバック)にある。このページでは、`return` と例外があるときの規則を説明する。文中の「層」は、1つのAspectが同じ位置に付けるAdviceのまとまりを指す（[順序と終了時Advice](advices.md#順序と終了時Advice)）。

通常の関数のexecutionに付けたAfterReturningは、暗黙・明示returnを含む正常終了で1回実行され、呼出元へ返る型変換後の値を受け取る。変換が失敗した場合はAfterThrowingへ進む。元の関数本体とAroundによる変換を関数境界で評価するため、内部の別関数・lambda・doのreturn、try/finallyの順序はJuliaの規則に従う。executionの `@AdviceRewrite`・AppendFront・AppendBackが足したコードの `return` は、関数全体でなくそのAspectの層を抜け、その値は層の正常な返り値になる。この値も戻り値型の変換、AfterReturning、Afterを通り、外側の層は内側の層の結果として受け取る。そうした層で足したコードが新しく作ったlocal変数は、その層の外からは見えない。

`@generated` 関数には[生成されたコードを包む終了時Adviceの規則](advices.md#@generated-関数へのAdvice)を適用する。

AfterThrowingは例外オブジェクトを受け取り、Adviceが正常に終了すれば`rethrow()`で同じ例外と発生元のbacktraceを維持する。Afterはfinallyとして正常・異常終了の両方で1回実行する。

| 失敗箇所 | その後のAdvice | 呼出元に届く例外 |
| :--- | :--- | :--- |
| Before、Around、対象、戻り値変換 | AfterThrowing → After | 元の例外 |
| AfterReturning | AfterThrowing → After | AfterReturningの例外 |
| AfterThrowing | After | AfterThrowingの例外 |
| After | なし | Afterの例外（進行中の例外より優先） |

Aspectが複数ある場合、各Aspectの層ごとに上表の経路を適用する。内側の層の終了時Adviceが先に実行され、その層を抜けた例外を外側の層の終了時Adviceが観測する。層の順序は[Adviceの順序](advices.md#順序と終了時Advice)を参照。

単純な変数への代入とstruct定義でも、AfterThrowingとAfterを使える。トップレベルの代入はglobalへの代入のまま、関数内の代入はlocalのままである。structのAfterReturningは定義の値 `nothing` を受け取る。AppendBackやRewriteのコードがあれば、全体の値はそのコードの最後の値のままで、AfterReturningの返り値に置き換わらない。moduleはトップレベルに置く必要があるため、終了時Adviceを付けられない。

callのcallee・引数・splat・keyword評価も例外監視範囲に含む。NoArg／WithArgsの選択によってAfterThrowingとAfterの適用範囲は変わらない。WithArgsのBeforeは引数を評価した後に実行する。引数の評価途中で失敗した場合、WithArgsの終了時Adviceには未確定の情報それぞれを`nothing`として渡す。評価済みの引数を再実行して補完しない。例外監視は引数内の代入に新しいローカルスコープを追加しないため、global、local、let、loop、closureの束縛は元コードの規則に従う。

WithArgs／Aroundのcallが変換時に[入力スコープの条件](weave.md#call-Adviceへ渡す入力の範囲)を満たさず拒否された場合は、実行時の例外監視へ進まない。

AfterとAfterThrowingの監視の範囲（joinpointの式全体）を `@goto` が横切る場合は、変換時に対応外として拒否する。Afterでは、範囲の内側から外側の `@label` へのgotoを拒否する。このgotoはfinallyを通らず、Afterを実行しないためである。AfterとAfterThrowingの両方で、外側から範囲の内側の `@label` へのgotoを拒否する。このgotoは監視のhandlerの内側へ入り、loweringの誤りになるためである。AfterThrowingだけの範囲から外へ出るgotoは、nativeと同じく監視を抜けるので受け付ける。gotoとlabelが両方とも範囲の内側、または両方とも外側にある場合は元のまま動く。入れ子の関数・lambda・generatorのlabelと、quoteの中の `@goto`（評価される補間を除く）は、外側の関数のgotoと対応しないので検査の対象外である。`strict=false` では、拒否したjoinpointを診断 `:unsupported` として記録し、元のコードのまま残す。executionの監視は関数の本体全体なので、本体の中のgotoはこの検査に当たらない。AppendFront・AppendBack・Rewriteが生成したコードの `@goto` にも同じ規則を適用する。そのコードの外へ飛んでAfterまたはAfterCompletionの監視を横切るgotoは変換時に拒否し、`strict=false` では該当するAspectの層を省いて診断を残し、他の層は保持する。生成したコードの中で完結するgoto、AfterThrowingだけの範囲から出るgoto、joinpointの中の `@label` へのgotoはこの検査に当たらない。

## 層の最終状態を受け取る

`@AdviceAfterCompletion(jp -> :(event -> ...))`（短縮名 `@ADAfterCompletion`）は、その層が外へ送る最終の状態を1つの事象として1回受け取る。同じ層のAfterThrowingやAfterがさらに例外を投げると、外へ進む例外が変わる。AfterCompletionは、そうした終了時Adviceまで処理した後の状態を受け取るので、層の結果を1か所で確かめられる。対象は通常のcallとexecutionだけである。代入・参照・for・generator・struct・短絡評価と連鎖比較・broadcast・`@generated` 関数のexecutionでは、変換時に対応外として拒否する。`strict=false` では診断 `:unsupported` を記録し、元のコードのまま残す。WithArgs版はない。

事象は `CompletionEvent` の値で、callbackを実行する直前までに確定した層の状態を表す。

| 事象 | 意味 |
| :--- | :--- |
| `Returned(value, phase)` | 層が正常値 `value` を得て、同じ層の終了時Adviceも正常に終わった。executionの本体の中の普通の `return` は関数の正常な返却なので、この事象になる |
| `Threw(exception, phase)` | その時点で層が外へ送る例外。対象が `E`、AfterThrowingが `F`、Afterが `G` を投げれば、`G` を持つ `Threw` を1回だけ受け取る |
| `Transferred(phase)` | callの引数の中の `return`・`break`・`continue` によって、そのcallの正常値を得ずに層を抜けた |

`phase` は、層に入った後なら `:layer`、層に入る前なら `:setup` である。WithArgsかAroundのAdviceを持つcallは、層に入る前にcalleeと引数を評価する。この評価の失敗や制御の移動は `:setup` の事象になり、その層のBeforeは実行しない。NoArgのAdviceだけを持つcallでは、引数の評価も層の中で行うので `:layer` になる。

callbackの正常な返り値は捨て、層の値はそのまま返る。callbackが例外 `H` を投げると、`H` が外へ進む。同じAfterCompletionを再び呼ばず、同じ層のAfterThrowingにも戻さない。外側の層の終了時Adviceが `H` を観測する。

通知の回数は、層に入った回数に従う。実行時の条件が偽の層は0回である。条件の評価が失敗した層も、層に入っていないので0回になる。外側のAroundが `proceed()` を呼ばなければ、外側の層は1回、内側の層は0回受け取る。2回呼べば、内側の層は2回受け取る。callback自身が例外を投げても、その層への通知は1回である。

AfterCompletionの監視の範囲を `@goto` が横切る場合は、Afterと同じ規則で拒否する。

```julia
using AspectWeaver
input = quote
    events = Any[]
    work(x) = x > 0 ? x : error("negative")
    function run(x)
        try
            work(x)
        catch err
            err
        end
    end
    (run(2), run(-1), events)
end
advice = @AdviceAfterThrowing(jp -> :(e -> throw(ArgumentError("replaced")))) &
    @AdviceAfterCompletion(jp -> :(event -> push!(events, event)))
output = weave(input, [Aspect(@PointcutExecutionFunction(:work), advice)])
value, failure, events = Core.eval(Module(:CompletionExample), output)
@assert value == 2 && failure isa ArgumentError
@assert events[1] isa Returned && events[1].value == 2 && events[1].phase == :layer
@assert events[2] isa Threw && events[2].exception === failure
@assert length(events) == 2
```

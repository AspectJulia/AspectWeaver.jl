# 印を付けた式からPointcut候補を得る

[English](../en/suggestions.md)

Pointcutをまだ決めていないときは、選びたい式に `@attr target` を付けて `suggest_pointcuts` に渡す。`suggest_pointcuts` はPointcutの候補を作り、候補ごとに、対象を選んだ数、取りこぼした数、余分に選んだ数を返す。`@attr` の書き方は[属性タグ](attributes.md)、選択の確かめ方は[選択と生成コードの調査](debugging.md)を参照する。

`save_order(order)` だけを選ぶ条件を探す例。

## 1. 選びたい式に印を付ける

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    save_order(order, retries)
    load_order(id)
end
suggestions = suggest_pointcuts(marked; tag=:target)
@assert suggestions.status == :ok
@assert length(suggestions.targets) == 1
println(render_suggestions(suggestions))
```

```text
Pointcut suggestions: 1 targets, 8 candidates; status=ok
Search limits: (seeds_per_target = 8, lexical_scopes_per_target = 4, specific_union_branches = 32, negative_scope_candidates = 32); union_truncated=false
rank | hit | missed | extra | requires tag | canonical DSL
1 | 1 | 0 | 0 | false | PC(:call_function; pattern=:save_order, argc=1, file="", line=0)
  Dedicated selector inferred from target syntax.
2 | 1 | 0 | 0 | true | (PC(:call_function; pattern=:save_order, argc=1, file="", line=0) & Tagged(:target))
  Retains the example tag; requires that label on future input.
3 | 1 | 0 | 0 | true | (PC(:call_function; pattern=:save_order, argc=nothing, file="", line=0) & Tagged(:target))
  Retains the example tag; requires that label on future input.
4 | 1 | 0 | 0 | true | (PC(:call_function; pattern=nothing, argc=1, file="", line=0) & Tagged(:target))
  Retains the example tag; requires that label on future input.
5 | 1 | 0 | 0 | true | (PC(:call_function; pattern=nothing, argc=nothing, file="", line=0) & Tagged(:target))
  Retains the example tag; requires that label on future input.
6 | 1 | 0 | 1 | false | PC(:call_function; pattern=:save_order, argc=nothing, file="", line=0)
  Dedicated selector inferred from target syntax.
7 | 1 | 0 | 1 | false | PC(:call_function; pattern=nothing, argc=1, file="", line=0)
  Dedicated selector inferred from target syntax.
8 | 1 | 0 | 2 | false | PC(:call_function; pattern=nothing, argc=nothing, file="", line=0)
  Dedicated selector inferred from target syntax.
DSL display is shortened to 180 characters; candidate.dsl stores the complete canonical DSL.
Evidence for this input only; choose a Pointcut, check Advice compatibility, then preview_weave.
```

`@attr target` は選びたい式の例示ラベルとして使う。呼出しを評価しないため、この例では `save_order`、`order` 等の定義は要らない。

## 2. 候補の件数を比べる

| 候補のPointcut（抜粋） | hits（印付きで選べた件数） | missed（印付きで選べなかった件数） | extra（印のない箇所を選んだ件数） | 印を残す必要 |
| :--- | :--- | :--- | :--- | :--- |
| `PC(:call_function; pattern=:save_order)` | 1 | 0 | 1 | なし |
| `PC(:call_function; pattern=:save_order, argc=1)` | 1 | 0 | 0 | なし |
| `PC(:call_function) & Tagged(:target)` | 1 | 0 | 0 | あり |

表の3候補を結果から取り出し、件数と完全なDSLを確認する。

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    save_order(order, retries)
    load_order(id)
end
suggestions = suggest_pointcuts(marked; tag=:target)

examples = [
    PC(:call_function; pattern=:save_order),
    PC(:call_function; pattern=:save_order, argc=1),
    PC(:call_function) & Tagged(:target),
]
rows = [only(filter(c -> c.dsl == string(pc), suggestions.candidates)) for pc in examples]
@assert [(c.hit_count, c.missed_count, c.extra_count) for c in rows] ==
    [(1, 0, 1), (1, 0, 0), (1, 0, 0)]
@assert [c.requires_tag for c in rows] == [false, false, true]
foreach(c -> println(c.dsl), rows)
```

```text
PC(:call_function; pattern=:save_order, argc=nothing, file="", line=0)
PC(:call_function; pattern=:save_order, argc=1, file="", line=0)
(PC(:call_function; pattern=nothing, argc=nothing, file="", line=0) & Tagged(:target))
```

`Tagged(:target)` を含む候補は、実際に選択するときも属性を残す必要がある。

候補には実際の `Pointcut` と、それを `string` で書き出した正規形の文字列 `dsl` が入る。同じ箇所を選ぶ候補でも、条件の異なるDSLは残る。保存したDSLは `parse_pointcut` で読み戻せる。

## 3. Pointcutを選び、previewでAdviceを確かめる

配列の番号ではなく、欲しい条件のDSLで候補を取り出す。上の例では名前と引数個数の条件を選ぶ。

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    save_order(order, retries)
    load_order(id)
end
suggestions = suggest_pointcuts(marked; tag=:target)

wanted = PC(:call_function; pattern=:save_order, argc=1)
chosen = only(filter(c -> c.dsl == string(wanted), suggestions.candidates))
@assert (chosen.hit_count, chosen.missed_count, chosen.extra_count) == (1, 0, 0)
@assert !chosen.requires_tag
@assert chosen.dsl == string(chosen.pointcut)

selection = select_joinpoints(marked, chosen.pointcut)
@assert length(selection.occurrences) == 1

aspect = Aspect(chosen.pointcut, @AdviceBefore(jp -> :(() -> nothing)); name=:save_trace)
trial = preview_weave(marked, [aspect])
@assert trial.summary.selected_count == 1
@assert trial.summary.applied_count == 1
println(render_preview(trial; view=:generated))
```

```text
Generated (AST display):
$(Expr(:toplevel, :(((()->begin
          $(Expr(:meta, :inline))
          nothing
      end))()), :(save_order(order)), :(save_order(order, retries)), :(load_order(id))))
```

候補の評価で確かめるのはPointcutの選択だけである。候補は `select_joinpoints`、`Aspect`、`preview_weave` に渡せるが、Adviceとの適合は別に確かめる。静的な検査の結果は、[Adviceとの適合を確かめる](#Adviceとの適合を確かめる)のとおり `advices` を渡して得られる。

## 選びたくない例を避ける

選びたくない式には別のタグを付け、そのタグを `negative_tag` に渡す。この負の例は対象に加えない。各候補の `forbidden_hits` には、その候補が選ぶ負の例が入り、`forbidden_count` はその件数である。負の例を1件でも選ぶ候補は、1件も選ばない候補すべての後ろに並ぶ。それぞれの組の中の順は、`negative_tag` を省いた場合と同じである。候補は除かず、順位だけを下げる。

`separable` は、タグを残さない候補の中に、全対象を選び、負の例を1件も選ばないものがあるかを表す。`false` なら、生成した専用Pointcutでは正の例と負の例を分けられない。`Tagged` を含む候補は印のある箇所だけを選ぶため、負の例を選ばなくても `separable` には数えない。`negative_tag` を省くと、`forbidden_hits` は空、`separable` と `negative_tag` は `nothing` となり、候補と順位は変わらない。`negative_tag` に `tag` と同じタグを渡すと `ArgumentError` になる。

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    @attr avoid save_order(order, retries)
    load_order(id)
end
suggestions = suggest_pointcuts(marked; tag=:target, negative_tag=:avoid)
@assert suggestions.separable
@assert length(suggestions.negatives) == 1

broad = PC(:call_function; pattern=:save_order)
demoted = only(filter(c -> c.dsl == string(broad), suggestions.candidates))
@assert demoted.forbidden_count == 1
best = first(suggestions.candidates)
@assert (best.hit_count, best.missed_count, best.forbidden_count) == (1, 0, 0)
println(render_suggestions(suggestions; limit=1))

unsplit = quote
    @attr target save_order(order)
    @attr avoid save_order(draft)
end
@assert suggest_pointcuts(unsplit; negative_tag=:avoid).separable == false
```

```text
Pointcut suggestions: 1 targets, 8 candidates; status=ok
Search limits: (seeds_per_target = 8, lexical_scopes_per_target = 4, specific_union_branches = 32, negative_scope_candidates = 32); union_truncated=false
Negative examples: 1 with negative_tag=avoid; candidates selecting one rank last.
rank | hit | missed | extra | forbidden | requires tag | canonical DSL
1 | 1 | 0 | 0 | 0 | false | PC(:call_function; pattern=:save_order, argc=1, file="", line=0)
  Dedicated selector inferred from target syntax.
DSL display is shortened to 180 characters; candidate.dsl stores the complete canonical DSL.
Showing 1 of 8; all candidates and occurrence positions are stored in the result.
Evidence for this input only; choose a Pointcut, check Advice compatibility, then preview_weave.
```

## Adviceとの適合を確かめる

使う予定のAdviceを `advices` に渡すと、各候補に、そのAdviceとの適合を静的に検査した結果が付く。検査は、`weave` が選択箇所ごとに行う静的な検査と同じである。`Aspect` を作るときのPointcutの検査に加え、選んだ各occurrenceで種類と引数の形式を調べ、次の場合を受け付けない。generatorは呼ばない。候補とその順位は、`advices` を省いた場合と変わらない。

- 外側のmacroや構文が形を決める位置（`@view`・`@simd` の引数など）、展開しない `@.` の引数の中、内側の融合したbroadcastに、何かを挿入するAdviceを付ける。`message` は `weave` が投げる `ArgumentError` と同じ
- broadcastの演算に、`WithArgs` のAdviceまたは `@AdviceAround` を付ける
- struct本体の `new` に、呼出しの枠を作るAdviceを付ける
- `@AdviceAfter`・`@AdviceAfterThrowing` が加える監視の範囲を、`@goto` が出入りする

| `advice_status` | 意味 |
| :--- | :--- |
| `:static_check_passed` | 静的な検査を通過した。weaveが受け付けることの保証ではない |
| `:check_after_generation` | 静的な検査は通過したが、生成したコードの検査で受け付けるかが決まる選択箇所を含む |
| `:unsupported` | `Aspect` のPointcutの検査、または選んだoccurrenceの1件以上で、静的な検査がAdviceを受け付けない |

生成したコードの検査で決まるのは、次の選択箇所である。

- `@generated` 関数の実行。generatorが返すAdviceのコードが、外側の名前を捕捉しない形でなければならない
- `@AdviceRewrite`・`@AdviceAppendFront`・`@AdviceAppendBack` を使う場合。返したコードが選択箇所のコードを置き換える、またはその前後に加わる
- 関数呼出しに、`WithArgs` のAdviceまたは `@AdviceAround` を付ける場合。呼出しの枠と生成したコールバックは、weaveがコードを出力するときに検査する。結果は `call_scope` によって変わる

`advice_issues` は、`:unsupported` または `:check_after_generation` となった選択箇所ごとに `(; occurrence, status, message)` を、選択の順に持つ。Pointcutの検査で受け付けないときは、`occurrence` を `nothing` とする1件だけを持つ。結果の `advices` は、検査に使った `Advices` である。`advices` を省くと、結果の `advices` と各候補の `advice_status` は `nothing`、`advice_issues` は空となる。

静的な検査を通過しても、generatorの引数の受付、返り値が `Expr` であること等の織込み時の検査はまだ済んでいない。Adviceを付けて実際に確かめるには、選んだ候補で `preview_weave` を呼ぶ。

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    save_order(order, retries)
end
trace = @AdviceBefore(jp -> :(() -> nothing))
suggestions = suggest_pointcuts(marked; tag=:target, advices=trace)
@assert suggestions.advices === trace
@assert all(c -> c.advice_status == :static_check_passed, suggestions.candidates)
println(render_suggestions(suggestions; limit=1))

withargs = suggest_pointcuts(marked; advices=@AdviceBeforeWithArgs(jp -> :(() -> nothing)))
best = first(withargs.candidates)
@assert best.advice_status == :check_after_generation
issue = only(best.advice_issues)
@assert issue.occurrence.id == only(best.hits).id
println(issue.message)

modules = quote
    @attr target module Orders
    end
end
after = suggest_pointcuts(modules; advices=@AdviceAfter(jp -> :(() -> nothing)))
rejected = first(after.candidates)
@assert rejected.advice_status == :unsupported
@assert only(rejected.advice_issues).occurrence === nothing
println(only(rejected.advice_issues).message)
```

```text
Pointcut suggestions: 1 targets, 8 candidates; status=ok
Search limits: (seeds_per_target = 8, lexical_scopes_per_target = 4, specific_union_branches = 32, negative_scope_candidates = 32); union_truncated=false
Advice check: static only, generators not called; static_check_passed is not a guarantee, check_after_generation and unsupported list advice_issues.
rank | hit | missed | extra | advice | requires tag | canonical DSL
1 | 1 | 0 | 0 | static_check_passed | false | PC(:call_function; pattern=:save_order, argc=1, file="", line=0)
  Dedicated selector inferred from target syntax.
DSL display is shortened to 180 characters; candidate.dsl stores the complete canonical DSL.
Showing 1 of 8; all candidates and occurrence positions are stored in the result.
Evidence for this input only; choose a Pointcut, check Advice compatibility, then preview_weave.

The call frame and generated callbacks are checked when the weave emits code; the result depends on call_scope
ArgumentError: Module definitions support only Before among insertion advice; After would place the module outside top level
```

## 複数の対象・位置・生成の限界

複数の式に印を付けると、すべての対象に対する `hits`・`missed`・`extra` を候補ごとに返す。候補は、対象を多く選び、余分な選択が少ないものから順に並ぶ。許す取りこぼしと余分の数で絞り込み並べ直すには、[`rank_suggestions`](#許す取りこぼしと余分の数で候補を絞る)を使う。現在の例に合っても、将来のコードで同じ意図を選べる保証はない。

`targets`、候補の `hits`・`extra` はoccurrenceの `Vector`、`missed` は `targets` からhitを除いた読取り専用の `AbstractVector` で、要素は `targets` の順に並ぶ。`Vector` が必要なら `collect` する。位置は `suggestions.selection_input` を参照する。位置の各項目は[選択と前後比較](debugging.md#選択と前後比較)を参照。

候補は対応する専用Pointcut、名前、静的な引数個数、字句上の関数・moduleの `Within` 条件等から有限個を作る。splatの実行時個数や実行時の値・型は推測しない。候補の生成数には上限があり、`generation_limits` と `union_truncated` で上限と打切りを確認できる。

関数の定義では、宣言した引数の並びをDSLで読み戻せる場合に、`args` の条件にした候補も作る。名前付きの関数には名前の条件の有無で2件、無名関数・arrow・doのcallbackには1件を加える。条件は宣言の数・位置とkeywordの区分・書いたままの型の注釈・可変長・既定値の有無を保つ。位置引数の名前は問わず、keywordの名前は保ち、既定値の式は条件に入れない。keywordは名前の順に並べるため、書いた順は候補に影響しない。型の別名の解決や、実行時のsubtypeとdispatchの推測は行わない。同じ名前で型の注釈だけが違う定義も、タグを残さずに区別できる。

型の注釈に `@NamedTuple` などのマクロを含み、`parse_pointcut` が読み戻せない場合は、`args` 付き候補を作らない。関数名・種類・タグ・`Within` による候補は通常どおり作り、型のマクロは展開しない。

```julia
using AspectWeaver

marked = quote
    @attr target load_record(x::Int) = x
    load_record(x::AbstractString) = x
end
suggestions = suggest_pointcuts(marked)
signature = PC(:execution_function; pattern=:load_record, args=[AType(:Int)])
candidate = only(filter(c -> c.dsl == string(signature), suggestions.candidates))
@assert (candidate.hit_count, candidate.missed_count, candidate.extra_count) == (1, 0, 0)
@assert !candidate.requires_tag
```

| 結果 | 次に確認すること |
| :--- | :--- |
| `status == :missing_tag` | 有効な印が構造index上にない。各対象式へ直接 `@attr` を付ける。通常のblockの印は子孫へ伝わらず、quote／inert内の印は無効 |
| `unsupported_targets` が空でない | 印のある対象でも、候補生成のfamilyが未対応のものがある。別の選択APIでも選べないという意味ではない |
| `union_truncated == true` | タグ不要の和集合候補の生成上限に達した。全対象の `missed` を確認する |

`render_suggestions(suggestions; limit=10)` は表示件数を制限し、総候補数と省略を表示する。全候補と位置は結果のフィールドから参照できる。

`suggest_pointcuts(expr; tag=:target, negative_tag=nothing, advices=nothing, dir=pwd(), strict=true, expand_dot_macro=false)` が実行するのは[前処理](debugging.md#調査APIが実行する処理)だけである。`expand_dot_macro=true` は `select_joinpoints` と同じく `@.` を展開してから候補を作る。`strict=false` で残した診断は `diagnostics` にある。

## 許す取りこぼしと余分の数で候補を絞る

`suggest_pointcuts` の順位は固定で、対象を多く選ぶ候補が先に来る。そのため、全対象を選ぶが余分な選択が100件ある候補は、対象を1件取りこぼすが余分な選択がない候補より前に並ぶ。「1件の取りこぼしは許すが、余分な箇所へAdviceを付けたくない」という判断は、`rank_suggestions` で保存済みの候補を絞り込み、並べ直して表す。

`rank_suggestions(suggestions; allow_tags=true, max_missed=nothing, max_extra=nothing, max_forbidden=nothing, allow_unsupported_advice=true, objective=:default)` は、先に制約で候補を除き、残った候補だけを `objective` の順に並べる。制約は次のとおりで、`nothing` は上限なしを表す。

| 引数 | 除く候補 |
| :--- | :--- |
| `allow_tags=false` | `requires_tag` が `true` の候補 |
| `max_missed` | `missed_count` が上限を超える候補 |
| `max_extra` | `extra_count` が上限を超える候補 |
| `max_forbidden` | `forbidden_count` が上限を超える候補 |
| `allow_unsupported_advice=false` | `advice_status` が `:unsupported` の候補 |

| `objective` | 順位 |
| :--- | :--- |
| `:default` | `suggest_pointcuts` と同じ順。対象を多く選ぶ候補、次に余分な選択の少ない候補を先にする |
| `:fewest_extra` | 余分な選択の少ない候補を先にし、同数なら対象を多く選ぶ候補を先にする |
| `:fewest_errors` | 取りこぼしと余分な選択の合計が少ない候補を先にし、同数なら対象を多く選ぶ候補を先にする |

どの `objective` でも、負の例を選ばない候補を先にし、残りの同順はタグ不要、構造の単純さ、正規形のDSLの順で決める。そのため、同じ入力と引数からは常に同じ順位を得る。件数の単位はXMLのoccurrenceで、ASTの異なる位置の数とは限らない。

結果は `RankedSuggestions` で、元の結果 `suggestions`、残った候補 `candidates`、`objective`、指定した制約 `constraints`、制約ごとに除いた候補の数 `rejected`、`status` を持つ。複数の制約に反する候補は、それぞれの制約に数える。`status` は、候補が残れば `:ok`、制約ですべて除いたら `:no_matching_candidate`、元の結果に候補がなければ `:no_generated_candidates` となる。候補の生成数には上限（`generation_limits`）があるため、空の結果は「今回生成した候補に該当するものがない」ことを表し、条件を満たすPointcutが存在しないことは表さない。

並べ直しは保存した `hits`・`missed`・`extra` 等の件数だけを読み、前処理、選択、Adviceのgeneratorを実行しない。元の結果は変えないので、同じ解析の結果を異なる条件で何度でも比べられる。制約を指定せず `objective=:default` とすると、元の結果と同じ候補を同じ順に返す。`render_suggestions(ranked; limit=10)` は、順位、制約、残った候補の数、空のときに除いた制約を表示する。

```julia
using AspectWeaver

marked = quote
    @attr target save_order(1)
    @attr target save_order(2)
    @attr target save_draft(0)
    save_draft(1)
    save_draft(2)
end
suggestions = suggest_pointcuts(marked)
broad = first(c for c in suggestions.candidates if !c.requires_tag)
@assert (broad.hit_count, broad.missed_count, broad.extra_count) == (3, 0, 2)

ranked = rank_suggestions(suggestions; allow_tags=false, max_missed=1, max_extra=0)
best = first(ranked.candidates)
@assert (best.hit_count, best.missed_count, best.extra_count) == (2, 1, 0)
@assert rank_suggestions(suggestions).candidates == suggestions.candidates
println(render_suggestions(ranked; limit=1))

none = rank_suggestions(suggestions; allow_tags=false, max_missed=0, max_extra=0)
@assert isempty(none.candidates) && none.status == :no_matching_candidate
println(none.rejected)
```

```text
Ranked Pointcut suggestions: 3 targets, 13 candidates; status=ok
Search limits: (seeds_per_target = 8, lexical_scopes_per_target = 4, specific_union_branches = 32, negative_scope_candidates = 32); union_truncated=false
Ranking: objective=default; allow_tags=false, max_missed=1, max_extra=0, max_forbidden=nothing, allow_unsupported_advice=true; kept 2 of 13 candidates; status=ok; counts are XML occurrences, not distinct AST positions.
rank | hit | missed | extra | requires tag | canonical DSL
1 | 2 | 1 | 0 | false | PC(:call_function; pattern=:save_order, argc=1, file="", line=0)
  Dedicated selector inferred from target syntax.
DSL display is shortened to 180 characters; candidate.dsl stores the complete canonical DSL.
Showing 1 of 2; all candidates and occurrence positions are stored in the result.
Evidence for this input only; choose a Pointcut, check Advice compatibility, then preview_weave.

(allow_tags = 6, max_missed = 8, max_extra = 5, max_forbidden = 0, allow_unsupported_advice = 0)
```

## 候補・選択・previewで同じ準備済み入力を使う

`suggest_pointcuts(context; tag=:target, negative_tag=nothing, advices=nothing)` は、[`InspectionContext`](inspection.md#準備済み入力を再利用する)の準備済みAST、index、選択結果のcacheを使う。前処理をやり直さず、`dir`・`strict`・`expand_dot_macro` はcontext作成時の設定に従う。結果は、同じ入力と設定でExprを渡した `suggest_pointcuts` と同じである。同じcontextを `select_joinpoints` と `preview_weave` に渡すと、候補の生成から選択、previewまでを1つのsnapshotで確かめられる。

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    save_order(order, retries)
    load_order(id)
end
context = prepare_inspection_context(marked)
suggestions = suggest_pointcuts(context; tag=:target)
wanted = PC(:call_function; pattern=:save_order, argc=1)
chosen = only(filter(c -> c.dsl == string(wanted), suggestions.candidates))
@assert (chosen.hit_count, chosen.missed_count, chosen.extra_count) == (1, 0, 0)

selection = select_joinpoints(context, chosen.pointcut)
@assert length(selection.occurrences) == 1

aspect = Aspect(chosen.pointcut, @AdviceBefore(jp -> :(() -> nothing)))
trial = preview_weave(context, [aspect])
@assert trial.summary.applied_count == 1
println(trial.summary)
```

```text
(selected_count = 1, applied_count = 1, issue_count = 0, kinds = Dict(:matched => 1))
```

## 選択済みのoccurrenceから候補を得る

印のないコードでは、同じ `InspectionContext` から選んだoccurrenceの配列を `suggest_pointcuts(context, targets; negatives=JoinPointOccurrence[], advices=nothing, negative_scope_exclusions=false)` に渡せる。`SelectionResult` は `.occurrences` を取り出して渡す。

```julia
using AspectWeaver

context = prepare_inspection_context(quote
    save_order(order)
    save_order(order, retries)
    load_order(id)
end)
targets = select_joinpoints(context, PC(:call_function; pattern=:save_order, argc=1)).occurrences
negatives = select_joinpoints(context, PC(:call_function; pattern=:load_order)).occurrences
suggestions = suggest_pointcuts(context, targets; negatives)
@assert suggestions.tag === suggestions.negative_tag === nothing
@assert all(c -> !c.requires_tag, suggestions.candidates)
@assert any(c -> c.hit_count == 1 && c.missed_count == 0 &&
                 c.extra_count == 0 && c.forbidden_count == 0, suggestions.candidates)
```

対象と負の例は、添字のない読出し・演算・引数の既定値を含むfull indexで照合する。この3機能の有効・無効を組み合わせた8種類のindexから得たoccurrenceを受け付ける。種類、式の型、AST位置、ファイル、行が一致する対象を一意に探す。入力の `id` と表示用の `path` は照合の根拠にせず、返すIDは結果内でだけ比較できる。負の例を選んだ候補の `forbidden_hits` と順位、`separable` の意味はタグを使う場合と同じで、負の例が空なら `separable` は `nothing` である。

同じcontextで得た値を渡すことは呼出し側の責任である。occurrenceには元のcontextを証明する情報がない。別のcontextでも公開フィールドが等しい値は受け付けられるため、由来の検証には使えない。各集合の重複は除き、full indexの順に並べる。一致がない値、複数に一致する値、解決後に対象と負の例が重なる指定は `ArgumentError` になる。対象が空でも負の例を検証し、`status == :missing_targets` と空の候補を返す。未対応のfamilyは `unsupported_targets` に残る。数値ID、Bool、単独のoccurrence、`SelectionResult`、任意のiteratorは受け付けず、`tag`・`negative_tag` との併用もできない。

候補の生成上限、DSL、順位、Adviceの静的検査は既存の規則に従う。full indexに存在しても、演算・既定値・添字のない読出しの専用候補を新たに生成する保証や、全対象を過不足なく選べる保証はない。タグを追加せず、元の入力・準備済みAST・渡したoccurrenceの属性を変更しない。前処理をやり直さず、プログラム本体もAdvice・Introductionのgeneratorも実行しない。既存のタグ付きExpr/context呼出しは引き続き使える。

## 負の例のある関数を除く候補を加える

`suggest_pointcuts(context, targets; negatives, advices=nothing, negative_scope_exclusions=false)` に `negative_scope_exclusions=true` を渡すと、負の例がある関数を除く候補を加える。既定の `false` では、候補・順位・結果の内容は変わらない。タグを使う呼出しと `rank_suggestions` にも影響しない。

加えるのは、名前と引数個数のあるcallの負の例のうち、同じ名前と個数の `PC(:call_function; pattern, argc)` が対象からも作られているものだけである。負の例を囲む最も内側の名前付き関数を `scope` として、`Except(base, base & Within(PC(:execution_function; pattern=scope)))` を作る。`base` は上の `PC(:call_function; pattern, argc)` である。module内だけにある負の例、名前付き関数の外にある負の例、callでない負の例からは作らない。

```julia
using AspectWeaver

context = prepare_inspection_context(quote
    save_order(order)
    suppressed() = save_order(order)
end)
calls = select_joinpoints(context, PC(:call_function; pattern=:save_order, argc=1)).occurrences
targets = filter(o -> !occursin("function", o.path), calls)
negatives = filter(o -> occursin("function", o.path), calls)
@assert suggest_pointcuts(context, targets; negatives).separable == false

suggestions = suggest_pointcuts(context, targets; negatives, negative_scope_exclusions=true)
best = first(suggestions.candidates)
@assert best.pointcut isa ExceptPointcut && suggestions.separable == true
@assert (best.hit_count, best.missed_count, best.extra_count, best.forbidden_count) == (1, 0, 0, 0)
@assert !suggestions.negative_scope_truncated
```

同じ `base` に負の例のある関数が複数あるときは、すべての関数を除く候補を1件と、関数ごとの候補を作る。関数の部分集合は列挙しない。加える候補は `generation_limits.negative_scope_candidates`（32件）までで、超えると残りは作らず `negative_scope_truncated` が `true` になる。`render_suggestions` にも表示する。すべての関数を除く候補を先に作るので、上限に達してもこの候補は残る。

加えた候補にも、他の候補と同じく、選択、DSLによる重複の除去、全対象と全負の例の採点、Adviceの静的検査、順位付けを行う。`separable` は、加えた候補を含め、生成した候補だけで判定する。対象と負の例が同じ関数にあるときは、その関数を除くと対象も外れるため、完全に分ける候補にならず、除いた対象は `missed` に数える。この候補は現在の入力の負の例に合わせたもので、将来のコードで同じ意図を選ぶ保証はない。

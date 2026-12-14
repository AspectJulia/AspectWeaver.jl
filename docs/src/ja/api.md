# 公開APIと対応表

[English](../en/api.md)

織込み・設定・登録のAPIは `AspectWeaver.Weaving`、調査・preview・候補生成のAPIは `AspectWeaver.Tools` に定義されている。ルートの `AspectWeaver` のAPIも同じ束縛を参照する。import例と拡張時の配置は[パッケージ内のmodule構成](modules.md)を参照。

## 変換の入口

| API | 動作 |
| :--- | :--- |
| `@weave aspects [name=value ...] begin ... end` | 呼出元のトップレベルで変換後のコードを実行し、最後の式の値を返す |
| `include_weaved([mapexpr,] scope, path; call_scope)` と `@useasp` | 指定Moduleでファイルを読み、marker以降を各式の評価前に織り込む。`mapexpr` を渡すと、各式を先に変換する。例と条件は[ソースAPI](source-api.md) |
| `@setupasp aspects [name=value ...]` | 呼出元Moduleに変換ツールを登録する補助マクロ |
| `weave(expr, aspects; config, dir, diagnostics, strict, call_scope, expect_matches, max_output_nodes)` | 登録せず新しいASTを返す。`expect_matches` は名前付きAspectごとの静的な選択件数を宣言する（[選択件数の契約](diagnostics.md#選択件数の契約)）。`max_output_nodes` は生成コードの `Expr` の数の上限を宣言する（[出力の大きさの上限](diagnostics.md#出力の大きさの上限)） |
| `setupasp(aspects; scope, config)` | 指定scopeに変換ツールを登録 |
| `check_registration(scope; config, toolsetname_header)` | `setupasp` が生成する名前、既存の束縛との衝突、登録の可否を、scopeを変えずに返す |
| `@asp expr` / `asp_code(expr)` | 変換して現在のマクロscope／設定scopeへ登録 |
| `@asp_nr expr` / `asp_code_nr(expr)` | ASTを返す |
| `asp_src(path)` / `asp_src_nr(path)` | ファイル全体を読み、登録／AST返却 |
| `Introduction` と `weave` / `setupasp(...; introductions=...)` | 選択した `struct` へ通常メソッド、outer constructor、親型（`IntroducedSupertype`）、既定値付きのfield（`IntroducedField`）を追加。制約は[Introduction](introductions.md) |

`@weave` のAspect列とオプションは、展開時に呼出元のグローバル環境で評価する。`@setupasp` の登録は実行時に行うため、その後の `@asp` は別のトップレベル評価で展開する。実行例と評価順は[トップレベルの織込み](weave.md)を参照。

`toolsetname_header` で `asp` の接頭辞を変えられる。入力、generatorの変換時実行、includeの基準は[AST変換](weave.md#weave-でASTだけを得る)と[ソースAPI](source-api.md)を参照。

`weave`、`@weave`、`preview_weave`、`include_weaved` と登録された変換関数は `call_scope=:fragment` を既定とする。`call_scope` は変換ごとのオプションで、`AspConfig` のフィールドではない。`:complete` を指定する条件は[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)、入口ごとの指定方法は[ソースAPI](source-api.md#call-Adviceと入力scope)を参照。

`setupasp` が登録する関数とマクロは、Adviceのgeneratorとその定義Moduleを保持する。generatorを一時Moduleで定義し、別のscopeへツールを登録した場合も、そのModuleを呼出し側で保持する必要はない。同じscopeと接頭辞で再登録すると既存のメソッドを置き換え、別のscopeの登録は独立して保持する。packageのprecompile中は、生成するメソッドと同じsignatureのメソッドを置き換える2回目の `setupasp` は `ArgumentError` となる。同じModuleでも、生成名が重ならない `toolsetname_header` は併用できる。

生成名が別のheaderと重なる場合、関数やマクロを定義する前に登録を拒否する。例えば `:asp` と `:asp_nr` は `@asp_nr` が重なるため、どちらの順に登録しても2回目は `ArgumentError` となる。この検査は、同じModuleに残っている以前の登録も対象にする。

`check_registration(scope; config=AspConfig(), toolsetname_header=config.toolsetname_header)` は、`setupasp` が生成する4つの関数の名前（`functions`）と2つのマクロの名前（`macros`）、そのうちscopeが既に持つ束縛（`existing`）、以前の `setupasp` が生成したメソッドを持つもの（`registered`）、そのscopeが所有する関数に束縛されていない名前や、生成メソッドの呼出しを妨げる既存メソッドがある名前（`conflicts`）、登録できるか（`allowed`）、できない場合の `ArgumentError` のメッセージ（`reason`、できる場合は `nothing`）を `NamedTuple` で返す。scopeの束縛とメソッドは変えない。別headerの生成名との衝突や、precompile中に生成済みのメソッドを置き換える登録は `allowed=false` となる。別headerと衝突した名前は `registered` に含まれ、理由は `reason` に示す。Aspect列、`precedence`、`introductions` は検査しない。

対応する入力に対して既存メソッドが優先されるか、メソッド選択が曖昧になる場合は、定義を追加する前に拒否する。keyword呼出しも検査する。たとえば、生成する `asp_src_nr(::AbstractString)` に対して既存の `asp_src_nr(::String)` がある場合や、生成する `@asp(ex)` に対して既存の `@asp(ex::Expr)` がある場合は拒否する。入力の型や引数の個数が重ならないメソッド、生成メソッドより広い型のメソッドは共存できる。通常実行時は同じ署名のメソッドを置き換えられる。

`setupasp` に渡した配列への追加・要素の置換・削除は、その後の変換にも反映される。generatorには関数、クロージャ、callable structを渡せる。`Function` のサブタイプであることは要求しない。

## 調査と設定の管理

`AspectBundle(owner::Module; pointcuts=NamedTuple(), aspects=NamedTuple(), introductions=Introduction[], instance=nothing)` は、名前付きPointcutとAspect、Introductionをmoduleから提供する値である。`instance` のSymbolは生成するAspect名に加わり、同じfactoryの結果を別の名前で同時に使える。`inspect_aspects(first::AspectBundle, rest::AspectBundle...; ...)` で合成したsnapshotを作れる。単独のbundleは `weave`、`preview_weave`、`setupasp` にも直接渡せる。bundleを渡す `weave` と `preview_weave` は `expect_matches`（[選択件数の契約](diagnostics.md#選択件数の契約)）と `max_output_nodes`（[出力の大きさの上限](diagnostics.md#出力の大きさの上限)）も受ける。`preview_weave` には、Exprの代わりに `InspectionContext` を第1引数にしてbundleを渡せる。選択、順序、名前とhelperの束縛は[moduleでの再利用](aspect-bundles.md)を参照。

選択箇所と変換結果を調べる例は[選択と生成コードの調査](debugging.md)、設定を調べる例は[設定の確認と変更](aspect-configuration.md)を参照。

| API | 動作 |
| :--- | :--- |
| `suggest_pointcuts(expr; tag=:target, negative_tag=nothing, advices=nothing, dir=pwd(), strict=true, expand_dot_macro=false)` / `suggest_pointcuts(context; tag=:target, negative_tag=nothing, advices=nothing)` | `@attr` で印を付けた式からPointcut候補を作り、同じ前処理済みAST上で対象・取りこぼし・余分な選択を比較する。`negative_tag` の印を付けた式は、選びたくない例として扱う。`advices` を渡すと、各候補とそのAdviceとの適合を、generatorを呼ばずに静的に検査する。contextを渡すと、その準備済み入力と設定を使う |
| `rank_suggestions(result; allow_tags=true, max_missed=nothing, max_extra=nothing, max_forbidden=nothing, allow_unsupported_advice=true, objective=:default)` | `suggest_pointcuts` の保存済み候補を、許す取りこぼし・余分な選択・負の例の数、タグの要否、Adviceの静的な検査の結果で絞り込み、`objective`（`:default`・`:fewest_extra`・`:fewest_errors`）の順に並べ直した `RankedSuggestions` を返す。選択とgeneratorは実行せず、元の結果は変えない。[許す取りこぼしと余分の数で候補を絞る](suggestions.md#許す取りこぼしと余分の数で候補を絞る)を参照 |
| `render_suggestions([io,] result; limit=10)` | 保存済み候補の件数とDSLを表示する。`RankedSuggestions` を渡すと、並べ直した候補と制約、除いた候補の数を表示する。IO省略時は文字列を返す |
| `select_joinpoints(expr, pointcut; dir, strict, expand_dot_macro)` | generatorを呼ばず、前処理済みASTとXML occurrence・位置・診断を返す |
| `inspect_support(expr, pointcuts; dir, strict, expand_dot_macro, detail=:compact)` | 準備済みASTと診断を全体で1つだけ持つ `CompactSupportInspection` を返す。各Pointcutの結果（`CompactSupportSelection`）は成否・occurrence・位置・実行時の条件に依存するIDだけを持つ。`SelectionResult(report, i)` と `SupportInspection(report)` で、既定の結果と同じ内容の独立した結果を作る。[多くのPointcutの結果をまとめて持つ](inspection.md#多くのPointcutの結果をまとめて持つ)を参照 |
| `inspect_support(expr, pointcuts; dir, strict, expand_dot_macro, detail=:counts)` | 工程の判定、診断、読んだファイルと、各Pointcutの成否・occurrenceの件数・実行時の条件にも依存するoccurrenceの件数（`CountSupportSelection`）だけを持つ `CountSupportInspection` を返す。準備済みASTとoccurrenceは作らない。件数と診断は既定の結果と同じ。[件数だけを調べる](inspection.md#件数だけを調べる)を参照 |
| `inspect_support_source(source, pointcuts; filename, dir, strict, expand_dot_macro, detail)` | ソース文字列を `Meta.parseall` で解析し、解析の工程（`parsing`）、未完成のソースか（`incomplete`）、解析したASTの `inspect_support` の結果（`support`）を持つ `SourceSupportInspection` を返す。構文の誤りと未完成のソースは解析の失敗で、後の工程は実行しない。[ソース文字列を解析して調べる](inspection.md#ソース文字列を解析して調べる)を参照 |
| `outer_constraints(result)` / `outer_constraints(report, i)` / `outer_constraints(input, occurrences)` | 選んだoccurrenceのうち、外側のマクロや構文（`@view`・`@simd`・`Threads.@threads`・`@kwdef`、`for` を重ねたgenerator、型付きの内包表記）が式の形を求める位置と、展開しない `@.` の引数や融合したbroadcastの内側にあるものの `OuterConstraint`（マクロ、求めるhead、weaveの変換、受け付けるか、メッセージ、代わりの候補）を返す。判定はweaveと同じ。[外側のマクロの制約を調べる](inspection.md#外側のマクロの制約を調べる)を参照 |
| `included_files(context)` / `included_files(result)` | contextの作成、選択、部分対応の検査の前処理がリテラルの `include` で読んだファイルを、読んだ順の `IncludedFile`（正規化したパス、読込み元のファイルと行、`:static` または `:runtime`）の列で返す。[前処理で読んだファイルを調べる](inspection.md#前処理で読んだファイルを調べる)を参照 |
| `selection_cache_stats(context)` / `clear_selection_cache!(context)` | contextの選択のキャッシュの結果の数（`entries`）、結果のoccurrenceの合計（`result_slots`）、参照の成否の回数（`hits`・`misses`）を返す。`clear_selection_cache!` は結果を捨てて回数を0に戻し、準備済みの入力と索引は残す。上限は `prepare_inspection_context` の `query_cache_capacity` で決める。[選択のキャッシュを調べて消す](inspection.md#選択のキャッシュを調べて消す)を参照 |
| `explain_selection(context, pointcut; occurrence=nothing)` | 準備済みcontextの各occurrence、または指定したoccurrenceが選ばれる理由・選ばれない理由を、名前・引数個数・引数条件・タグ・`Within` の成否と `\|`・`&`・`Except` の一致した側として返す。結果は `select_joinpoints` と常に一致する。実行時に判定する条件と説明できないPointcutはその旨を返す |
| `preview_weave(expr, aspects; ...)` / `preview_weave(expr, snapshot; ...)` | weaveを1回行い、各段階のAST、Aspect別選択、occurrenceごとの適用の予定（`OccurrencePlan`）、CFlowの入口の一覧（`CFlowEntryPlan`）、Introductionが置く予定のconstructorの一覧（`IntroductionConstructorPlan`）、診断と要約を保存する。`detail=:generated` は生成ASTと診断だけを、`detail=:summary` は診断と件数だけを保存する。`preview_weave(expr, aspects; expect_matches)` と `preview_weave(expr, snapshot; expect_matches)` は `weave` と同じ件数の契約を検査する。`max_output_nodes` も `weave` と同じ上限を検査する |
| `try_preview_weave(args...; kwargs...)` | `preview_weave` と同じ引数で呼び、成功すれば同じ `WeavePreview` を返す。失敗すれば例外を送出せず、失敗した工程・元の例外・取れた範囲のAST・選択の結果・診断を持つ `PreviewFailure` を返す。`preview_weave` の例外の動作は変えない。[generatorの実行と例外](debugging.md#generatorの実行と例外)を参照 |
| `render_preview([io,] preview; view, linenumbers, limit)` | 保存済みの比較または生成ASTを表示する。`limit` はoccurrence・CFlowの入口・Introductionのconstructor・診断の問題の行数の上限。IO省略時は文字列を返す。`detail=:summary` のpreviewは表示できない |
| `diff_previews(old, new)` | 保存済みの2つのpreviewを比べ、Aspect別の件数の増減、新しく選ばれた・外れた位置、対応付けられない位置、新規・解消した診断を返す。`detail=:full` と `detail=:summary` のpreviewを受け付ける |
| `report_data(result; aspects=nothing)` | 選択・部分対応の検査・preview・診断の結果を、`schema_version` 付きのNamedTuple・文字列・数値の値に変換する |
| `report_json([io,] result; aspects=nothing)` | `report_data` の値を依存パッケージなしでJSONに書く。IO省略時は文字列を返す |
| `compare_woven(code, aspects; setup, run, observe, events, intentional_events, identity, counts, compare, exception_message, weave_options)` / `assert_woven_matches(code, aspects; ...)` | 元のコードと織込み後のコードを新しいModuleで1回ずつ実行し、返り値・型・例外・副作用の順・同一性・評価回数のうち指定した観測を比べた `BehaviorComparison` を返す。後者は不一致で `BehaviorMismatchError` を送出する。[動作の比較](debugging.md#元のコードと織込み後のコードの動作を比べる)を参照 |
| `summarize_diagnostics(records)` | Aspect別の選択・適用件数と、問題・種類別の診断件数をまとめる |
| `inspect_aspects(aspects; config, sym_prefix, precedence, introductions)` / `inspect_aspects(scope)` | 指定した列またはModuleの現在の登録から浅い設定snapshotを作る |
| `explain_precedence(aspects, precedence; pair)` / `explain_precedence(snapshot; pair)` | generatorを実行せずに優先順位を説明する。循環する成分・閉路・循環を待つAspectを分け、有効な順では2つの前後が制約の経路によるか選び方によるかを示す。[優先順位を説明する](advices.md#優先順位を説明する)を参照 |
| `filter_aspects(predicate, snapshot; precedence)` | 条件に合うAspectを残した新しいsnapshotを返す。doブロックで使える |
| `reorder_aspects(snapshot, permutation; precedence)` | 現在の列を並べ替え、優先順位を再検証したsnapshotを返す |
| `reconfigure(snapshot; config, sym_prefix, precedence, introductions)` | Aspectの列と `registration_indices` を保ったまま、設定を検証して置き換えた新しいsnapshotを返す |
| `weave(expr, snapshot; ...)` / `setupasp(snapshot; scope)` | snapshotの設定で変換する／明示的に登録する。`weave` は `expect_matches`（[選択件数の契約](diagnostics.md#選択件数の契約)）と `max_output_nodes`（[出力の大きさの上限](diagnostics.md#出力の大きさの上限)）も受ける |

確認・filter・並べ替え・再設定はModuleの登録を変更しない。各APIが実行する処理は[調査APIが実行する処理](debugging.md#調査APIが実行する処理)、保存した位置の参照先と浅いコピーの範囲は[設定の確認と変更](aspect-configuration.md)を参照。

`suggest_pointcuts` は `PointcutSuggestions` を返す。`selection_input`、`tag`、`targets`、`unsupported_targets`、`candidates`、`diagnostics`、`status`、`generation_limits`、`union_truncated`、`negative_tag`、`negatives`、`separable`、`advices` を保持する。`status` は通常 `:ok`、有効な印がなければ `:missing_tag`、候補生成のfamilyが未対応の対象を含めば `:unsupported_targets` となる。`negative_tag` を省くと、`negative_tag` と `separable` は `nothing`、`negatives` は空になる。`advices` を省くと、`advices` は `nothing` になる。

各候補は `PointcutSuggestion` で、実際の `pointcut`、正規形の `dsl`、occurrenceの `Vector` の `hits`・`extra`、`targets` からhitを除いた読取り専用の `AbstractVector` の `missed`、タグ保持の要否 `requires_tag`、条件の説明 `explanation`、選んだ負の例の `forbidden_hits`、Adviceの静的な検査の結果 `advice_status`（`:static_check_passed`・`:check_after_generation`・`:unsupported`、`advices` を省くと `nothing`）とその内訳 `advice_issues` を持つ。`hit_count`・`missed_count`・`extra_count`・`forbidden_count` は各配列の件数。実行例、順位、位置と生成上限は[印を付けた式からPointcut候補を得る](suggestions.md#印を付けた式からPointcut候補を得る)を参照。

`rank_suggestions` は `RankedSuggestions` を返す。元の結果 `suggestions`、制約を満たす候補を `objective` の順に並べた `candidates`、`objective`、指定した制約の `constraints`（`allow_tags`・`max_missed`・`max_extra`・`max_forbidden`・`allow_unsupported_advice`）、同じ名前で制約ごとに除いた候補の数を持つ `rejected`、`status`（`:ok`・`:no_matching_candidate`・`:no_generated_candidates`）を持つ。件数はXMLのoccurrenceの数で、空の結果は今回生成した候補の中に該当がないことを表す。

## Pointcut

専用マクロの引数と選ぶ構文、名前の照合、選択の確かめ方は[Pointcutの種類](pointcuts.md#Pointcutの種類)にまとめている。

`a | b` はPointcutの和集合、`a & b` は積集合、`Except(base, exclude)` は差集合を作る。`Except` は `ExceptPointcut` の別名で、`exclude` に実行時の条件を含めると `ArgumentError` になる。結合の順序と合成の制約は[Pointcut同士の合成](pointcuts.md#Pointcut同士を組み合わせる)、差集合は[差集合](pointcuts.md#差集合)を参照。

`string(pc)` と `repr(pc)` はPointcutをJuliaのコードの文字列にし、`parse_pointcut(text)::Pointcut` はその文字列を評価せずに読み戻す。組込みの条件は `string(c)` で同じ形式の文字列になり、`parse_condition(text)::PointcutCondition` で単独で読み戻す（[条件だけを保存する](pointcuts.md#条件だけを保存する)）。どちらも `limits = PointcutDSLLimits(; max_bytes, max_nodes, max_depth, max_parse_depth)` を受け、その呼出しだけ既定より厳しい上限で読む。形式と制約は[文字列として保存して読み戻す](pointcuts.md#文字列として保存して読み戻す)を参照。

`NamePrefix`、`Tagged`、`ModulePath`、`Broadcasting`、`Within`、`WithinModule`、`InSourceFile`、`AtSource`、`HasKeyword`、`HasWhereUpperBound`、`ReferenceKind` は `PointcutCondition` の条件を作り、`pc & condition` の結果は `FilteredPointcut` になる。条件を単独で `Aspect` へは渡せない。例は[条件を組み合わせる](pointcuts.md#条件を組み合わせる)、ファイルと行による条件は[ソースのファイルと行で絞る](pointcuts.md#ソースのファイルと行で絞る)、keywordの宣言による条件は[keywordの宣言で絞る](pointcuts.md#keywordの宣言で絞る)、`where` の上限による条件は[型変数の上限で絞る](pointcuts.md#型変数の上限で絞る)、参照の最後の操作による条件は[参照の最後の操作で絞る](pointcuts.md#参照の最後の操作で絞る)を参照。

`CFlow`、`CFlowBelow`、`RuntimeArgs`、`RuntimeIf`、`RuntimeTarget` は実行時に判定する条件（`DynamicCondition`）を作る。`RuntimeTarget` は、callのframeが確定した呼び出し先で同じ構文のcallを分ける。条件と制約は[実行時の条件](pointcuts.md#実行時の条件)を参照。`capture_cflow_context()` は `propagate_tasks=true` のcflowの状態を `CFlowContext` として保存し、`with_cflow_context(f, context)` は既存のTaskでその状態を当てて `f()` を呼ぶ（[既存のTaskへ状態を渡す](pointcuts.md#既存のTaskへ状態を渡す)）。

`Pointcut(kind; ...)` とその公開alias `PC` は、22種類のkindからPointcutの値を作る（[Pointcut factory](pointcuts.md#Pointcut-factory)）。macroの呼出しを選ぶ `:macro_call`、macro定義を選ぶ `:macro_definition`、短絡評価を選ぶ `:short_circuit`、連鎖比較を選ぶ `:chained_comparison`、引数の既定値を選ぶ `:default_argument` 以外は、専用マクロ相当の値である。各マクロに適用できるAdviceの詳細は[Pointcutの対応範囲](pointcuts.md#対応範囲)にある。

| 公開マクロ | 選択する構文 | 適用できるAdvice |
| :--- | :--- | :--- |
| `@PointcutExecutionFunction` | 名前付き関数の本体 | Before／Around／After系、対応するWithArgs |
| `@PointcutExecutionDoBlock(args=nothing)` | doブロックのcallback本体 | 同上 |
| `@PointcutExecutionArrow(args=nothing)` | `->` の本体 | 同上 |
| `@PointcutExecutionAnonymousFunction(args=nothing)` | `function (...) ... end` の無名関数本体だけ | 同上 |
| `@PointcutCallFunction` | 呼出し | 同上。WithArgsの制限は[calls](calls.md) |
| `@PointcutAssignment` | 通常・参照・更新代入 | Before／AST置換／After系、対応するWithArgs。`proceed` のAroundは拒否 |
| `@PointcutAssignmentArray` | 配列参照への代入 | 同上 |
| `@PointcutAssignmentStruct` | fieldへの代入 | 同上 |
| `@PointcutReference` / `@PointcutReferenceArray` / `@PointcutReferenceStruct` | 参照式の基底変数／添字参照／field参照 | 同上 |
| `@PointcutUpdateAssignment` | 更新代入 | 同上 |
| `@PointcutFor` / `@PointcutGenerator` | 通常for／generator式（comprehensionを含む） | Before／AST置換／After系 |
| `@PointcutModule` / `@PointcutStruct` | module／struct宣言全体 | AST置換／Append／Before。structは終了時Adviceも使える |
| `@PointcutXPath` | 構造XMLの要素 | 実際に選択した構文の制約に従う |

短縮名は[Pointcut factory](pointcuts.md#Pointcut-factory)、無名関数用マクロの引数は[元構文による無名関数の選択](pointcuts.md#元構文による無名関数の選択)、静的な引数条件は[関数の引数条件](signatures.md)、`@attr` によるタグは[属性タグ](attributes.md)を参照。

## Adviceのgeneratorとコールバック

Adviceの種類、構文ごとのコールバックの引数、generatorが受け取るjoinpointのフィールドは[Advice](advices.md#Adviceの種類)にまとめている。

generatorは織込み中にjoinpointを受け取り、Exprを返す。挿入型のExprは実行時に呼ぶ関数を表す。

| マクロ | generator | 実行時コールバックの先頭引数 |
| :--- | :--- | :--- |
| `@AdviceBefore` | `jp -> callback_expr` | なし |
| `@AdviceAfterReturning` | 同上 | 正常終了の値 |
| `@AdviceAfterThrowing` | 同上 | 例外オブジェクト |
| `@AdviceAfter` | 同上 | なし |
| 上記の `WithArgs` 版 | 同上 | 上記の後にjoinpointの情報 |
| `@AdviceAfterCompletion` / `@ADAfterCompletion` | 同上 | 層の最終状態の `CompletionEvent`（`Returned`・`Threw`・`Transferred`）。callとexecutionだけで、WithArgs版はない |
| `@AdviceRewrite` / `@ADRewrite` | `(jp, original) -> replacement_expr` | 変換時のAST置換（AspectJulia時代の `@AdviceAround`） |
| `@AdviceAround` / `@ADAround` | `jp -> :(proceed -> ...)` | 元の呼出しまたは関数本体を実行する `proceed` |
| `@AdviceAroundWithArgs` / `@ADAroundArgs` | call: `jp -> :((proceed, refs, info) -> ...)`; execution: `jp -> :((proceed, info) -> ...)` | `proceed` と評価済み引数の情報。どちらも `:typed` が既定で `:mutable` を指定可 |
| `@AdviceAppendFront` / `@AdviceAppendBack` | `jp -> added_expr` | 元式の前／後に式を追加 |
| `@AdviceNothing` | なし | 元式を保持 |

WithArgsの追加情報はexecutionなら `info`、callなら `refs, info`、referenceなら `refs`、assignmentなら `refs, value`、更新代入なら `refs, value, op`。`info.args` と `info.kargs` で値を取得する。generatorのjoinpointには元式や名前等の静的情報がある。

call／execution／assignment／referenceのWithArgsは、形式を省略すると型を保持する `:typed` を使い、先頭に `:mutable` を指定すると可変形式になる。形式の違いは[型を保持する引数情報](calls.md#型を保持する引数情報)と[参照と代入](references.md)を参照。

```julia
using AspectWeaver
advice = @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, info.args)))
input = quote
    seen = Any[]
    value = identity(7)
    (value, seen)
end
diagnostics = WeaveDiagnostic[]
output = weave(input, [Aspect(@PointcutCallFunction(:identity), advice)];
    diagnostics, call_scope=:complete)
@assert Core.eval(Module(:ArgumentExample), output) == (7, Any[(7,)])
@assert only(diagnostics).selected_count == 1
```

generatorが参照する `seen` を含む入力全体を渡すため、`call_scope=:complete` を指定する（[条件](weave.md#call-Adviceへ渡す入力の範囲)）。

Aspectごとに1つの層を作り、優先順位の高い層が外側になる（[Aspectの優先順位](advices.md#Aspectの優先順位)）。Frontは元式の値、Backは追加式の値を返す。終了時Adviceと例外の規則は[終了時のAdvice](control-flow.md)、AfterCompletionの事象は[層の最終状態を受け取る](control-flow.md#層の最終状態を受け取る)を参照。

## 制約

生成コードの全文表示は既定で無効。不正な設定・Adviceの合成・generatorの契約違反はエラーとして停止する。未対応構文の扱いと寛容モードは[変換結果の診断](diagnostics.md)を参照。主な制約は次のページにある。

- 構文ごとの対応：[ASTの構文対応](syntax.md)、[Pointcutの対応範囲](pointcuts.md#対応範囲)
- broadcast：[broadcastの選択とAdvice](pointcuts.md#broadcastの選択とAdvice)
- callのWithArgs／Around：[WithArgsを使う呼出しAdvice](calls.md)、[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)
- `preserve_module` とincludeの基準：[設定と例外](configuration.md)、[ファイル全体とASTを変換する](source-api.md#ファイル全体とASTを変換する)
- AspectJuliaで書いたコード：[AspectJuliaからの移行](migration.md)

## APIリファレンス

パッケージの版は `Base.pkgversion(AspectWeaver)` で取得する。

各APIのdocstringは英語版の[APIリファレンス](../en/api.md#API-reference)を参照。

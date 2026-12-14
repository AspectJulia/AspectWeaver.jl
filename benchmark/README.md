# 織込みの計測

利用者提供のCSV・DataFrames・Optimを対象とする実ソース変換とruntime比較は、[専用の測定スクリプトと再現手順](sample_performance.md)を参照する。

## スクリプトの一覧

コマンドはリポジトリルートで実行する。どれも依存の導入や解決はしない。表の `...` は `julia --startup-file=no --project=.` を表す。

| スクリプト | 測るもの | 短く動かす方法 |
| --- | --- | --- |
| `weave.jl` | 合成ASTでの `weave` | `julia --startup-file=no --project=. benchmark/weave.jl out.csv`（約2秒） |
| `weave_source.jl` | 実ソースでの `weave`・`preview_weave`・`select_joinpoints` | `... benchmark/weave_source.jl out.csv --weaving-src <基点>/src/weaving` |
| `weave_stages.jl` | `weave` の段階ごとのprobe（重なりあり、合算しない） | `... benchmark/weave_stages.jl out.csv --smoke` |
| `startup_workload.jl` | 新しいprocessでの読込みと初回・定常の実行 | `... benchmark/startup_workload.jl out.csv plain\|mutable\|typed --smoke` |
| `startup_weave.jl` | 初回の `weave` と、段階を組み直した参照pipeline | `... benchmark/startup_weave.jl out.csv plain\|mutable\|typed\|whole\|pipeline 1 1 no .` |
| `run_performance_probes.py` | `weave_stages.jl` と `startup_workload.jl` を新しいprocessで順に実行 | `python benchmark/run_performance_probes.py --julia <exe> --project . --output <空のdir> --mode smoke` |
| `run_startup_weave.py` | `startup_weave.jl` を固定した条件で実行 | 固定した条件を準備してから実行する。手順はファイル冒頭を参照 |
| `runtime.jl`、`runtime_summary.py` | 織り込んだコードと手書きJuliaの定常実行の比較 | `... benchmark/runtime.jl --check <dir>` |
| `runtime_extended.jl` | 上の比較の追加16対 | `... benchmark/runtime_extended.jl --check <dir>` |
| `runtime_current.jl` | 上の比較から選んだ20対（`docs/src/*/runtime-performance-current.md` の測定） | `... benchmark/runtime_current.jl out.csv <AST・IRの出力dir>`（約30秒） |
| `equivalence.jl`、`equivalence_cases.jl` | 2つのrootの抽出結果が同じかの比較（時間は測らない）。`equivalence_cases.jl` はその正準の文字列の回帰の検査 | `... benchmark/equivalence.jl --base . --candidate . --out <dir> --only <regex>`、`... benchmark/equivalence_cases.jl` |
| `sample_performance.*`、`prepare_sample_performance.py`、`run_sample_performance.py`、`summarize_sample_performance.py` | 利用者提供ライブラリでの測定 | [sample_performance.md](sample_performance.md) |
| `sample_improvements.*` | 準備済みcontextのAPIと通常のAPIの比較 | [sample_improvements.md](sample_improvements.md)。PIDの受渡しが必要 |

`run_performance_probes.py` と `run_startup_weave.py` は `--julia` に渡したJuliaを直接起動する。測定中はほかの重い処理を動かさない。`run_performance_probes.py` の `--timeout-seconds` は、各processの制限時間を正の有限値で秒単位で指定する（既定1800秒）。不正な値は出力の作成や測定を始める前に拒否する。制限時間を超えるとprocessを打ち切り、`processes.json` に `status: TIMEOUT` を残して失敗終了する。終了コードが0でも、期待する測定CSVがない、空である、見出しだけである場合は `status: FAIL_OUTPUT` と `output_problems` を残して失敗終了する。入力のhashは `lib/julia/` の標準sysimage（`sys.dll`・`sys.so`・`sys.dylib` のうち存在するもの）を含み、打ち切り後も前後で照合する。回帰の確認は `python benchmark/test_run_performance_probes.py`。

`run_performance_probes.py` は測定前に、PowerShell が使える環境ではCPU累積時間とメモリの参考情報を最大12件取得し、`background.log` に保存する。この観測の上限は `--timeout-seconds` とは独立した固定の30秒である。診断の待機時間を抑えるための上限であり、どの環境でも30秒以内に完了することを保証するものではない。`environment.json` の `background_status` は、取得成功が `available`、PowerShell が見つからない場合が `unavailable`、時間超過が `timeout`、起動失敗が `launch_error`、非ゼロ終了が `nonzero_exit` となる。`background_exit` は成功・非ゼロ終了では実際の終了コード、それ以外では `null` を記録する。観測できなかった理由はログに残し、Julia の処理を続ける。観測の失敗や情報の欠落から、競合する負荷がないとは判断できない。Julia の時間超過・失敗・出力の欠落・入力の変化は、引き続き測定の失敗として扱う。

`run_startup_weave.py` のsysimageは `--sysimage` で明示する。省略すると、`--julia` の1つ上のdirectoryにある標準の配置（Windowsは `lib/julia/sys.dll`、Linuxは `lib/julia/sys.so`、macOSは `lib/julia/sys.dylib`）を使う。見つからなければ出力先を作る前に失敗するので、同じ出力先で走らせ直せる。解決したimageはhashの対象に入り、凍結した全てのcommandへ `--sysimage` として渡る。実行の前に、凍結したcommandの一覧を固定の規則から組み直して照合し、空・短縮・重複・出力先の付け替えがあれば子processを起動せずに拒否する。終了した子processの数が計画より少ない実行は不完全として失敗にし、実行中に一度でも入力の変化を観測したときは、後で元に戻っても失敗にする。`--prepare-only` はsysimageを調べるためにもJuliaを起動しない。回帰の確認は `python benchmark/test_run_startup_weave.py`。

`run_startup_weave.py` の `--process-timeout-seconds` は `--prepare-only` で指定し、各processの制限時間を秒単位で固定する（既定180秒、2700秒以下の正の有限値。小数も指定できる）。たとえば `--process-timeout-seconds 240` は15件全てを240秒にする。不正な値は出力先の作成前に拒否する。値は `freeze.json` の `process_timeout_seconds` に保存し、実行前に15件全てのcommandの制限時間と照合する。`--execute-frozen` では、このoptionを180秒と明示しても拒否する。制限時間を超えたprocessは `processes.json` に `outcome: TIMEOUT` を残し、測定は失敗終了する。全体の経過時間は各processの終了後に2700秒を超えていないか確認するため、全ての処理が2700秒以内に終わる保証はない。

設定欄のない凍結データは180秒として扱うが、15件全てのcommandと入力・runnerなどのhashが一致する必要がある。設定欄に不正な値があるときは既定値へ置き換えず、実行前に拒否する。異なるrunnerで準備した古い凍結データは引き続き拒否するため、準備時と同一のrunnerで実行するか、新しい出力先で準備し直す。

`sample_*` は CSV・DataFrames・Optim を解決済みの別環境と `.sample/` を前提にするため、このリポジトリの環境だけでは動かせない。

次の測定器は、1つの処理の時間と割当を測る。依存の導入や解決はせず、多くは2つのrevisionを比べるための出力のhashも書く。基点を測るときは、`--project` に基点の写しを渡す。使い方の詳細と列の意味は各ファイルの冒頭にある。

| スクリプト | 測るもの | 短く動かす方法 |
| --- | --- | --- |
| `argument_conditions.jl` | `ArgumentSpec` の列からexecutionのPointcutを作る処理と、DSLへの書出し | `... benchmark/argument_conditions.jl out.csv --smoke` |
| `around_hazard.jl` | 大きな関数の実行に多数のAroundを付けたweave。`--count` は本体を走査する回数だけを数える | `... benchmark/around_hazard.jl out.csv` |
| `aspect_construction.jl` | generatorを共有するAspectとAspectBundleの構築 | `... benchmark/aspect_construction.jl out.csv` |
| `broadcast_guards.jl` | 選択が `@.` の外にあるときの、展開していない `@.` の検査 | `... benchmark/broadcast_guards.jl out.csv --only <正規表現>` |
| `bundle_weave.jl` | AspectBundleによる小さなASTのweave | `... benchmark/bundle_weave.jl out.csv` |
| `call_arity.jl` | 索引のXMLとwalkの選択が求める、callの位置引数の個数 | `... benchmark/call_arity.jl out.csv --smoke` |
| `call_scope_cost.jl` | 大きな入力の少数のcallを選ぶときの、program全体のcall scopeの解析 | `... benchmark/call_scope_cost.jl out.csv` |
| `call_timing_reuse.jl` | 1つのcallに多数のAdviceを付けたときの、call frameの時点の解析。`--dump` と `--count` も受ける | `... benchmark/call_timing_reuse.jl out.csv` |
| `cflow_entries.jl` | 複数のAspectが同じ入口にCFlowを使うweave | `... benchmark/cflow_entries.jl out.csv` |
| `composite_selection.jl` | K個のselectorの和の選択と、実行時の条件を持つ合成のweave・guard・説明 | `... benchmark/composite_selection.jl out.csv --smoke` |
| `display_path.jl` | 表示用のpathの生成 | `... benchmark/display_path.jl out.csv --smoke` |
| `dsl_codec.jl` | 大きな入力でのPointcut DSLの読み書き | `... benchmark/dsl_codec.jl out.csv` |
| `dynamic_guard.jl` | 実行時の条件を持つPointcutのweave | `... benchmark/dynamic_guard.jl out.csv` |
| `execution_bindings.jl` | 引数がB個のexecutionのframeの束縛と、そのweave | `... benchmark/execution_bindings.jl out.csv --smoke` |
| `exit_advice.jl` | 終了時のAdviceを織り込んだcallの実行（成功と例外の経路） | `... benchmark/exit_advice.jl out.csv` |
| `generated_layers.jl` | `@generated` のexecutionで、generatorが返すコードを各層で包む処理 | `... benchmark/generated_layers.jl out.csv` |
| `generated_marker.jl` | `@generated` の印がある入力での `structure_index` | `... benchmark/generated_marker.jl out.csv` |
| `include_weaved.jl` | 約1k・10k・50k行の生成したファイルでの `include_weaved` と、その各部分 | `... benchmark/include_weaved.jl out.csv --samples 1` |
| `indexed_call_refs.jl` | `functions[i](x)` のような添字の呼出し先へのWithArgs Adviceの実行 | `... benchmark/indexed_call_refs.jl out.csv --smoke` |
| `introduction_cost.jl` | Adviceだけの逐次の読込みと、多数のIntroductionを持つstruct | `... benchmark/introduction_cost.jl out.csv` |
| `introduction_lookup.jl` | 選択したstructからのIntroductionの登録の検索 | `... benchmark/introduction_lookup.jl out.csv --smoke` |
| `many_params.jl` | ASTの1つの位置にある多数のjoinpointと、1つのjoinpointの多数の層 | `... benchmark/many_params.jl out.csv --smoke` |
| `pointcut_conditions.jl` | Pointcutの条件を `&` で1つずつ加える処理、まとめて加える処理、DSLから読む処理 | `... benchmark/pointcut_conditions.jl steady out.csv`。`first <case> <K>` は新しいprocessで初回の1回を測る |
| `precedence_order.jl` | 優先の順の解決 | `... benchmark/precedence_order.jl out.csv` |
| `reference_chain.jl` | 長い参照の鎖 | `... benchmark/reference_chain.jl out.csv` |
| `reorder_aspects.jl` | `reorder_aspects` | `... benchmark/reorder_aspects.jl out.csv` |
| `rewrite_layers.jl` | 大きな本体へのRewriteの層 | `... benchmark/rewrite_layers.jl out.csv` |
| `runtime_cflow_depth.jl` | 入れ子の深さと条件の数に対するCFlowの状態の費用。Taskごとの表とscoped valueを比べる | `julia --project=. benchmark/runtime_cflow_depth.jl <出力dir> 1` |
| `suggest_missed.jl` | Pointcutの提案が保持する取り逃しの量 | `... benchmark/suggest_missed.jl out.csv 1 10` |
| `suggest_names.jl` | 名前が違う対象と同じ対象でのPointcutの提案 | `... benchmark/suggest_names.jl out.csv 1 10` |
| `suggest_pointcuts.jl` | 多数の同じ対象・違う対象と、深い入れ子でのPointcutの提案 | `... benchmark/suggest_pointcuts.jl out.csv` |
| `syntax_key.jl` | 深さと幅を変えた型の構文での `syntax_key` | `... benchmark/syntax_key.jl out.csv --smoke` |
| `unframed_calls.jl` | frameのない元のcallに対する、生成したAdviceの監査 | `... benchmark/unframed_calls.jl out.csv --smoke` |
| `vector_copy.jl` | 構文の中のisbitsのvectorの複製と、それを複製するpreview | `... benchmark/vector_copy.jl out.csv --smoke` |
| `withargs_validation.jl` | 参照と代入のjoinpointへのWithArgsの検証と、動的なguardの検証 | `... benchmark/withargs_validation.jl out.csv --only <正規表現>` |
| `xpath_literal.jl` | 両方の引用符を含む値のXPathの文字列literalと、それを使う選択 | `... benchmark/xpath_literal.jl out.csv` |

## 合成ASTでの織込み

外部benchmarkパッケージは不要。

```sh
julia --startup-file=no --project=. benchmark/weave.jl output.csv
```

固定した9ケースで、ASTの幅・呼出しの深さ・アスペクト数・一致件数を変える。ケースごとに診断で件数を求め、追加で2回warm-upし、各試行の直前に `GC.gc()` を実行して7回計測する。時間（秒）・割当回数・割当byteの各中央値、最小時間、Julia版とOSをCSVへ保存する。各試行の3指標は `output.csv.samples.csv` へ保存する。入力が変わっていないことも確認する。

割当回数は `Base.gc_alloc_count(measurement.gcstats)` で取得する。Julia 1.13.1の実装では、同じ `@timed` 区間のGC統計差分に含まれる `malloc + realloc + poolalloc + bigalloc` の合計である。ASTノード数やbyte数からの推定値ではない。Juliaが追跡する割当を数えるため、外部ライブラリの全malloc回数とは一致しない。Baseの内部APIを使うので、別のJulia版で測定するときはその版の実装と `@timed` の返却値を確認する。

測定対象は `weave` の変換処理。生成コードの実行時間、Juliaの起動・初回コンパイル、診断配列を明示して取得する追加コストは計測値に含めない。比較は同じマシン・入力・warm-up・sample数で行い、時間の揺らぎと割当量を併記する。閾値だけでテストを落とさない。

前後比較では、対象revisionの `src/` と `Project.toml` を別directoryへ固定し、同じ既存 `Manifest.toml` と同じ拡張 `benchmark/weave.jl` を使う。依存の導入や解決を測定に混ぜず、実行前後にsource・Project・Manifestのhashが変わらないことを確認する。測定器全体と `const CASES` から `node_count` 定義の直前までのfixture部分もSHA-256で固定する。改行を正規化したhashと生byteのhashは区別する。

## 実ソースと再利用の織込み

`weave_source.jl` は、`weave.jl` の平坦な `identity(i)` 入力では表れない入れ子と実ソースの費用を測る。外部benchmarkパッケージは不要で、出力の正規化hashにはstdlibの `SHA` を使う。

| ケース | 入力 | 選択 |
| --- | --- | --- |
| `weaving_call_push`、`weaving_exec_all` | `src/weaving` の全 `.jl` | `@PointcutCallFunction(:push!)`、`@PointcutExecutionFunction(nothing)` |
| `weaving_call_few` | `src/weaving` | `@PointcutCallFunction(:pushfirst!)`。大きな入力で選択が少ない（基点の `src/weaving` では2件） |
| `CSV_*`、`DataFrames_*`、`Optim_*` | `.sample/` の各ライブラリの `src` | 上と同じ2種。`strict=false` |
| `nested_20x10` | `identity` を深さ10で重ねた20文 | `@PointcutCallFunction(:identity)` |
| `worst_select_all` | `src/weaving` | call・execution・代入・参照・for・generator・module・structの8アスペクト。`strict=false` |
| `quoted_data_small_code`、`quoted_data_small_code_exec` | `nested_fixture(20, 3)` の60文と、`src/weaving` 全体を引用した定数 `QUOTED_DATA` | `@PointcutCallFunction(:identity)`、`@PointcutExecutionFunction(nothing)`。`strict=false` |
| `quoted_data_generated` | `quoted_data_small_code` に `@generated` の定義1つを足したもの | `@PointcutExecutionFunction(nothing)`。`strict=false` |
| `quoted_data_extension` | `quoted_data_small_code` に、独自の `extract` を持つ葉 `QuotedDataToken()` の呼出しを足したもの（索引をXMLで作る） | `@PointcutCallFunction(:identity)`。`strict=false` |
| `weaving_exec_all_bare`、`worst_select_all_bare` | `src/weaving` | `weaving_exec_all`、`worst_select_all` と同じ。`weave` に診断配列を渡さない |
| `tools_preview_reuse` | `src/weaving` | `@PointcutExecutionFunction(nothing)`。1つのcontextから `preview_weave` を5回 |
| `tools_preview_reuse_generated`、`tools_preview_reuse_summary` | `src/weaving` | `tools_preview_reuse` と同じ。`detail=:generated`、`detail=:summary` を渡す |
| `tools_select_reuse` | `src/weaving` | 1つのcontextから `select_joinpoints` を5回 |
| `many_call_<N>`、`many_call_argc_<N>`、`many_exec_<N>`、`many_exec_args_<N>` | `src/weaving` | 完全一致の名前が異なるN個（10・100・1,000）のアスペクト。`PointcutCallFunction(name)`、`PointcutCallFunction(name, 1)`、`PointcutExecutionFunction(name)`、`PointcutExecutionFunction(name, [AAny()])`。`strict=false` |
| `xml_filter_select_k<K>` | `src/weaving` | `@PointcutXPath("//call")` に組込み条件K個（1・3・6）を付けた `FilteredPointcut`。条件は `Broadcasting(false)`、`NamePrefix("")`、`NamePrefix("p")`、`NamePrefix("pu")`、`NamePrefix("pus")`、`NamePrefix("push")` の先頭K個。測定区間の外で作ったXMLの索引から、毎回新しいquery cacheで5回選ぶ |
| `xml_filter_weave_k6` | `src/weaving` | `xml_filter_select_k6` と同じPointcutで `weave`。`strict=false` |
| `xml_composite_and_<M>`、`xml_composite_or_<M>`、`xml_composite_except_<M>`、`xml_composite_unshared_<M>` | `src/weaving` | 完全一致の名前が異なるM個（10・100）の `q = PointcutCallFunction(name)` と共通の `p = @PointcutXPath("//call")` から作る合成Pointcut。`p & q`、`q \| p`、`Except(p, q)`、共有なしの `q \| PointcutExecutionFunction(name)`。測定区間の外で作ったXMLの索引から、M個を1つのquery cacheで選ぶことを毎回新しいcacheで5回行う |
| `within_deep_<S>`、`within_walk_<S>`、`within_xml_<S>` | 関数定義を深さ300で入れ子にし、各定義に `identity(i)` の呼出しを20個置いた合成入力（`within_fixture`） | `PointcutCallFunction(:identity) & Within(scope)`。scopeの `<S>` は、どこにもない関数の `absent`、最も外側の定義の `outer`、その内側のすべての定義の `nested`（`PointcutExecutionFunction(nothing) & Within(外側の定義)`）。`within_deep_*` は `weave`、`within_walk_*` と `within_xml_*` は測定区間の外で作った走査の索引とXMLの索引から、毎回新しいquery cacheでoccurrence番号を5回選ぶ。`strict=false` |
| `depth<D>_xml_few`、`depth<D>_walk_few`、`depth<D>_walk_all` | 呼出しを深さDで入れ子にした連鎖（`deep_fixture`）。各段に葉の呼出しを1つ置き、各連鎖の最も内側を `deep_target` にする。`depth400` は400段×4本、`depth25` は25段×64本で、呼出しの数はほぼ同じ | すべての呼出しが抽出され、深さだけが違う。`xml_few` は `@PointcutXPath("//call[@name='deep_target']")`（XMLの索引）、`walk_few` は `PointcutCallFunction(nothing)` に `NamePrefix("deep_t")` を付けた `FilteredPointcut`（走査の索引）で、どちらも連鎖ごとに1件を選ぶ。`walk_all` は `PointcutCallFunction(nothing)` ですべてを選ぶ。`weave`、`strict=false` |
| `depth<D>_index_xml`、`depth<D>_index_walk` | `depth<D>_*` と同じ | 選択なし。`structure_index` をXMLで、または `PointcutCallFunction(nothing)` の走査の計画で5回作る。出力hashは最後の索引のoccurrence数 |
| `weaving_xml_few` | `src/weaving` | `@PointcutXPath("//call[@name='pushfirst!']")`。XMLの索引で選択が少ない。`strict=false` |

実ソースのfixtureはディレクトリ内の全 `.jl` を相対pathの順に読み、どの深さにある `include(...)` の呼出しも除いて1つの `:toplevel` にまとめたものである。行番号ノードのfile名は相対pathにする。助言はすべて `@AdviceBefore(jp -> :(() -> nothing))` である。`worst_select_all` のcallはXPath `//call[not(@parallel='true') and not(starts-with(@name, '.'))]` で選ぶ。内側の融合broadcastへの助言は `strict=false` でも例外になるため、ドット付きのcallだけを除く。`.sample/` のライブラリがなければ、そのケースはCSVに `NOT_RUN` として残す。例外で止まったケースは `ERROR` とし、残りのケースを続ける。

`many_*` の名前には、fixtureが定義する関数の名前を辞書順に先頭から使う。`src/weaving` の名前は1,000個より少ないため、足りない分はどこにも現れない名前で補う。

`worst_select_all` はcallを `@PointcutXPath` で選ぶ。`weave` は、XPathで選ぶPointcutが1つでもあると、すべてのアスペクトをXMLの索引から選ぶ。このため、このケースは組込みPointcutの述語による選択を通らず、XMLの経路を測る。

いまの `src/weaving` には、docstringの付いた `@generated` の定義（`src/weaving/joinpoint/callfunction.jl` の `shared_empty_kargs`）がある。`strict=true` の `@PointcutExecutionFunction(nothing)` はこれを未対応として例外にする。`--weaving-src` を省いていまの `src/weaving` を使うと、`weaving_exec_all`、`weaving_exec_all_bare`、`tools_preview_reuse` と、その `detail` を変えた2ケースは `ERROR` になる。比較では下の手順どおり基点の `src/weaving` を渡す。

ケースごとに選択件数と問題件数を測定区間の外で数え、3回warm-upし、各試行の直前に `GC.gc()` を実行して9回計測する。各試行の時間・割当byte・割当回数・GC時間と出力hashを `output.csv.samples.csv` に、中央値・最小時間・Julia版・OSと、末尾の `ms_per_operation`・`bytes_per_operation` を `output.csv` に保存する。出力hashは、`weave` と `preview_weave` では出力Exprの `repr`、`detail=:summary` の `preview_weave` では `preview.summary` の `repr`、`select_joinpoints` ではoccurrenceの一覧をSHA-256にしたものである。`tools_preview_reuse_generated` の出力hashは `tools_preview_reuse` と一致する。gensymの番号 `#数字` は初出順の番号に置き換える。warm-upと全試行の出力hashが一致しない場合と、入力が変わった場合はそのケースを `ERROR` にする。入力の確認では、全Exprノード・head・引数の数・葉を `===` で比べる。`deepcopy` との `==` は使わない。toolsのケースでは、contextの `selection_input` のhashが測定の前後で同じであることも確かめる。

測定区間は `weave`（`_bare` 以外は毎回新しい診断配列を渡す）、5回の `preview_weave`（毎回新しい診断配列を渡す）、または5回の `select_joinpoints` と最後の結果のoccurrence一覧の文字列化である。fixtureの読込み、`prepare_inspection_context`、出力hashの計算、Juliaの起動と初回コンパイル、生成コードの実行は含めない。時間・割当の中央値は測定区間1回分の合計である。`ops_per_sample` は測定区間に含まれる `weave`・`preview_weave`・`select_joinpoints` の呼出し回数（toolsと `xml_filter_select_*`・`xml_composite_*`・`within_walk_*`・`within_xml_*`・`depth<D>_index_*` のケースは5、他は1）であり、`ms_per_operation` は時間の中央値、`bytes_per_operation` は割当byteの中央値をこの回数で割った値である。`tools_select_reuse` では文字列化の費用も5回に割り振られる。

基点と候補の比較では、2つのprojectで同じfixtureを使う。基点の `src/weaving` を固定し、両方に `--weaving-src` で渡す。既存の `Manifest.toml` を共有し、依存の導入・解決は行わない。他のCPU負荷が大きい作業を止め、リポジトリルートで次を順に実行する。

```powershell
$base = ".tmp/weave_source/base"
New-Item -ItemType Directory -Force $base | Out-Null
git archive --format=tar -o .tmp/weave_source/base.tar cbea89c7bcf2e9ddc8a7187e2625f4ed1899ce6b src Project.toml
tar -x -f .tmp/weave_source/base.tar -C $base
Copy-Item Manifest.toml $base/
julia --startup-file=no "--project=$base" benchmark/weave_source.jl .tmp/weave_source/base1.csv --weaving-src $base/src/weaving --sample-root .sample
julia --startup-file=no "--project=$base" benchmark/weave_source.jl .tmp/weave_source/base2.csv --weaving-src $base/src/weaving --sample-root .sample
julia --startup-file=no "--project=$base" benchmark/weave_source.jl .tmp/weave_source/base3.csv --weaving-src $base/src/weaving --sample-root .sample
julia --startup-file=no --project=. benchmark/weave_source.jl .tmp/weave_source/new1.csv --weaving-src $base/src/weaving --sample-root .sample
julia --startup-file=no --project=. benchmark/weave_source.jl .tmp/weave_source/new2.csv --weaving-src $base/src/weaving --sample-root .sample
julia --startup-file=no --project=. benchmark/weave_source.jl .tmp/weave_source/new3.csv --weaving-src $base/src/weaving --sample-root .sample
julia --startup-file=no --project=. benchmark/weave_source.jl --summarize .tmp/weave_source/base_summary.csv .tmp/weave_source/base1.csv .tmp/weave_source/base2.csv .tmp/weave_source/base3.csv
julia --startup-file=no --project=. benchmark/weave_source.jl --summarize .tmp/weave_source/new_summary.csv .tmp/weave_source/new1.csv .tmp/weave_source/new2.csv .tmp/weave_source/new3.csv
```

`--summarize` は、ケースごとに3つのprocess中央値の中央値と範囲、全試行の最小時間、byte・割当回数・GC時間の中央値を書き、3processの出力hashが一致するかを示す。基点と候補の出力hashを比べれば、意味の一致を確かめられる。`--weaving-src` を省くとこのcheckoutの `src/weaving` を、`--sample-root` を省くとリポジトリルートの `.sample` を使う。`--only <正規表現>` を渡すと、名前が一致するケースだけを測り、CSVにもその行だけを書く。たとえば `--only '^tools_preview_reuse'` は `detail` の3モードを測る。測定の前後で、基点のsource・Project・Manifestと `weave_source.jl` のSHA-256を記録する。

## 生成コードの定常実行

WithArgs の省略時は `:typed` を使う。以下の比較fixtureでは、従来のmutableケースに `:mutable` を明示し、過去の測定と同じlayoutを維持する。

`runtime.jl` は既存18組、call／executionの型保持形式（`:typed`）4組、代入の追加6組、参照読出しの追加6組の計34組で、AOP／手書きJuliaを比較する。代入の追加分は更新・分割代入のmutable形式2組と、配列・field・更新・分割代入の型保持形式4組。織込み、登録、初回コンパイルと起動時間は対象外。手書き側も同じ助言の副作用、処理順、結果と例外を実装する。追加の `runtime_extended.jl` はmutable／typed各8ケースの16対を扱い、例外、再入、情報の保持と計算したcalleeも含む。`weave_stages.jl` と `startup_workload.jl` は `run_performance_probes.py` から直列実行する。probeの区間は重複するため、合算してweave全体時間とは比較しない。

`weave` は組込みPointcutを、XMLを作らない1回のAST walkと述語で選ぶ。`weave_stages.jl` ではこの経路を `index_ast_walk` と `select_walk_per_input` で測る。`index_ast_xml` と `xpath_cached_per_input` は、XPathや拡張のPointcutで使うXMLの経路を測る。2つの経路の選択結果が同じことを測定前に確かめる。`startup_weave.jl` の `pipeline` は段階を組み直した参照実験で、索引と選択はXMLの経路である。

既存のroot環境と依存を使い、他のCPU負荷が大きい作業を止めて、次を順に実行する。出力directoryは先に作成する。依存の導入・解決は行わない。

```powershell
julia --startup-file=no --project=. benchmark/runtime.jl --check .tmp/runtime/ir
julia --startup-file=no --project=. benchmark/runtime.jl .tmp/runtime/run1.csv
julia --startup-file=no --project=. benchmark/runtime.jl .tmp/runtime/run2.csv
julia --startup-file=no --project=. benchmark/runtime.jl .tmp/runtime/run3.csv
python benchmark/runtime_summary.py .tmp/runtime/run1.csv .tmp/runtime/run2.csv .tmp/runtime/run3.csv .tmp/runtime/summary.csv
```

3つのCSVは別々のJuliaプロセスで作る。`runtime.jl` と `runtime_current.jl` は、各プロセスがCSVの全行に、起動ごとに1回作るUUID version 4の `run_uuid`、`julia_version`、fixtureの識別 `fixture_id`（`runtime.jl` とケース名のCRC32Cとケース数）、起動時刻 `started_unix_ms` を書く。`fixture_id` の形は `runtime.jl:crc32c=<8桁の16進数>:cases=<ケース数>` で、CRC32Cは標準ライブラリ `CRC32c` の公開の関数 `crc32c` で求める。`CRC32c` は `SHA` と同じく既定の `LOAD_PATH` から読み込み、projectに依存を加えない。集計器は出力fileを作る前に、次の入力を拒んで終了コード1で止まる。同じ実体のfile（同じpath、相対と絶対など表記の違い、symbolic linkとhard link）、入力のどれかと同じ実体の出力file（開いて測定データを切り詰める前に拒む）、3つで重なる `run_uuid`（名前を変えた写しを含む）、異なる `julia_version` か `fixture_id`、識別列のある形式と旧形式の混在。各fileの中では、caseごとの `(sample, variant)` の組が `{1..9} × {plain, aop}` とちょうど一致しない行の集まり（範囲外のsample、未知のvariant、重複、欠け）と、値域の外の測定値（`iterations` が正の整数でない、`seconds` が有限の正でない、`bytes`・`allocations` が非負の整数でない、`gctime` が有限の非負で `seconds` 以下でない）を、file・行・case・sample・variant・列を示して拒む。`checksum` が空・非数値・負・小数・UInt64の範囲外（符号なし10進整数でない）の行と、`fixture_id` の `cases=<N>` がCSVの異なるcase名の数と一致しないfileも拒む。反復数が同じcaseでprocess間のchecksumが違う場合も拒む（反復数はprocessごとに調整するため、同じ反復数だけを照合する）。`python -O` でも同じ検査を行う。数値が偶然一致するだけの独立な起動は受ける。識別列のない旧形式のCSVだけの3つは受け、結果の `independence` 列を `unverified-legacy`（独立性は未確認）とし、標準エラーに警告を出す。識別列があれば `verified` とし、`process1_run_uuid`〜`process3_run_uuid` を残す。集計器の回帰は `python benchmark/test_runtime_summary.py` で確かめる（Pythonの標準libraryのみ）。

各プロセスは計測前に意味assertionを実行する。反復入力は直前の結果を非線形に変換し、最後に状態と戻り値のchecksumを返す。関数を特殊化する共通barrier内で計測し、sample間で手書き／AOPの実行順を交替する。CSVはsampleごとの時間、反復数、byte、割当回数、GC時間とchecksumを保持する。集計器は各プロセス9sampleの中央値を求め、その3中央値の中央値と範囲を出力する。

時間・割当とも1回の操作あたりへ正規化する。割当回数には上記のBase内部APIを使う。0 byte／0回は測定区間の実測値であり、未取得値ではない。別のJulia版ではAPIを確認し直す。速度閾値を合否条件には使わない。

参照読出しの追加分は配列・field・連鎖の各既定形式と型保持形式で、同じ状態変更とchecksumを検証する。この追加分はallocationと代表IRだけを比較し、時間は比較しない。

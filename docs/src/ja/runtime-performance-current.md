# 素のJuliaとの性能比較

[English](../en/runtime-performance-current.md)

現行実装へAdviceを加える費用を調べるため、同じ効果を手書きしたJuliaと、AspectWeaverで織り込んだコードを比較した。

## 実行時間の結果

可変形式のWithArgsでは、引数情報を受け取るだけのケースにも時間と割当が加わった。型保持形式ではその費用が小さいケースがある。倍率の読み方は[利用時の判断](#利用時の判断)を参照する。

| ケース | 時間 ns/op 手書き → 織込み | 倍率 織込み÷手書き [3プロセスの範囲] |
| :--- | ---: | ---: |
| execution Before・小処理 | 1.64 → 1.65 | 1.01 [0.99〜1.01] |
| execution Before・計算処理 | 70.70 → 70.84 | 1.00 [1.00〜1.00] |
| execution AfterReturning | 1.66 → 1.67 | 1.01 [1.00〜1.01] |
| execution After／finally | 1.65 → 1.65 | 1.00 [0.99〜1.02] |
| execution 構文置換Around | 1.67 → 1.67 | 1.00 [1.00〜1.01] |
| call Before | 1.65 → 1.65 | 1.00 [1.00〜1.00] |
| call WithArgs・受取のみ・可変 | 1.68 → 12.60 | 7.49 [7.44〜8.45] |
| call WithArgs・消費・可変 | 1.69 → 25.86 | 15.32 [15.25〜15.32] |
| call WithArgs・受取のみ・型保持 | 1.64 → 1.64 | 1.00 [1.00〜1.00] |
| call WithArgs・消費・型保持 | 1.67 → 1.67 | 1.00 [1.00〜1.00] |
| call 終了時WithArgs・可変 | 1.68 → 51.29 | 30.58 [30.53〜30.66] |
| call 終了時WithArgs・型保持 | 1.65 → 1.65 | 1.00 [1.00〜1.00] |
| スカラー代入 | 0.55 → 0.55 | 1.00 [1.00〜1.01] |
| 配列代入WithArgs・可変 | 0.75 → 6.65 | 8.92 [8.36〜9.79] |
| 配列代入WithArgs・型保持 | 0.74 → 0.75 | 1.00 [0.99〜1.00] |
| 配列参照WithArgs・可変 | 0.60 → 7.24 | 12.05 [11.11〜13.02] |
| 配列参照WithArgs・型保持 | 0.60 → 0.60 | 1.00 [1.00〜1.00] |
| 例外経路 | 2165.99 → 2162.17 | 1.00 [1.00〜1.00] |
| execution 空Before | 1.65 → 1.66 | 1.00 [1.00〜1.01] |
| call 空Before | 1.65 → 1.65 | 1.00 [1.00〜1.00] |

### 割当の観測

| ケース | B/op・回/op 手書き → 織込み |
| :--- | ---: |
| call WithArgs・受取のみ・可変 | 0・0 → 64・2 |
| call WithArgs・消費・可変 | 0・0 → 64・2 |
| call WithArgs・受取のみ・型保持 | 0・0 → 0・0 |
| call WithArgs・消費・型保持 | 0・0 → 0・0 |
| call 終了時WithArgs・可変 | 0・0 → 64・2 |
| call 終了時WithArgs・型保持 | 0・0 → 0・0 |
| 配列代入WithArgs・可変 | 0・0 → 48・1 |
| 配列代入WithArgs・型保持 | 0・0 → 0・0 |
| 配列参照WithArgs・可変 | 0・0 → 48・1 |
| 配列参照WithArgs・型保持 | 0・0 → 0・0 |
| 例外経路 | 16・1 → 16・1 |

## 比較した20組

対象はfunction execution、call、スカラー・配列代入、配列参照である。Before、AfterReturning、After／finally、構文置換Around、WithArgsの型保持形式と可変形式、空のAdvice、例外経路を含めた。WithArgsは情報を受け取るだけの例と、値を消費する例を分けた。

手書き側も同じ順序でtraceと累積値を更新する。引数情報を使わない例では、フレーム構築を手書き側に追加せず、同じ観測可能な効果だけを再現する。したがって、フレームの構築費用は測定対象の機構の費用に含まれる。

| 範囲 | ケース |
| :--- | :--- |
| execution | Beforeの小処理／計算処理、AfterReturning、After、構文置換Around、空のBefore |
| call | Before、WithArgsの受取のみ／消費、終了時WithArgs、空のBefore |
| 代入・参照 | スカラー代入、配列代入のWithArgs、配列参照のWithArgs |
| 例外 | 同じ例外を送出・捕捉し、終了時の効果を確認 |

この集合は全構文の網羅試験ではない。Around、実行時に計算する呼出し先、フレームの外部保持、closureの各形式、field・入れ子の参照などは今回の測定に含めない。既存の96ファイルのサンプル調査も、この20組の実行時測定とは別である。

## 測定条件と集計

Windows x86_64、AMD Ryzen 9 7950X（16 core／32論理CPU）で、Julia 1.13.1を使った。Juliaのスレッド数は1で、既存のoffline環境で次節のコマンドを実行した。

新しいプロセスを3回起動し、各プロセス内で手書き側と織込み側の実行順を交互に変えて9組を測った。表の時間は各プロセスの中央値の中央値、倍率はその比、範囲は3プロセス間の最小〜最大である。各組では、4つのUInt64入力（オーバーフロー境界を含む）と257回の連続呼出しで、先に意味の一致を確かめた。計時中も、戻り値のchecksum、trace、累積値、配列とfieldの値、例外の同一性が一致することを確認した。空Adviceと型保持／可変の引数消費例は、実際のループのLLVM出力も保存した。割当はループ内のものを含めて `@timed.bytes` と `Base.gc_alloc_count(@timed.gcstats)` で記録した。

反復数は、手書き側のバッチが20 msに達するまで増やした（上限2²⁴回。織込み側が100 msを超える場合は両側を同じ短い反復数にし、下限1024回）。正の計時値は `time_ns` の最小刻み100 nsの1000倍を超える。1操作当たり1 ns未満の値は、長いループの平均である。手順の詳細は [benchmark/README.md](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/benchmark/README.md) を参照する。

## 準備と初回実行の扱い

packageの読込み、fixtureの準備・weave・`Core.eval`、最初の意味検査、warmupと計測用barrierの準備は、実行時間の表に含めず、別に記録した。Juliaは通常のJITで実行しており、準備・評価にはコード生成など、初回の意味検査にはJITとassertionの処理が含まれる。3回の実行とも、読込み時の警告はなかった。

## 再測定

測定コードは [benchmark/runtime_current.jl](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/benchmark/runtime_current.jl)、手書きと織込みの定義は [benchmark/runtime.jl](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/benchmark/runtime.jl) にある。既存依存を利用できるリポジトリのルートで実行する。手順は依存の導入・解決を行わない。

1. 次の環境変数を測定用PowerShellへ設定する。新しく測定するときは、表と同じJulia 1.13.1と、このcheckoutを参照する既存の依存環境を用意する。

```powershell
$env:JULIA_NUM_THREADS = "1"
$env:OPENBLAS_NUM_THREADS = "1"
$env:JULIA_PKG_OFFLINE = "true"
$env:JULIA_PKG_PRECOMPILE_AUTO = "0"
New-Item -ItemType Directory -Force .tmp/runtime-current | Out-Null
```

2. 各コマンドを新しいプロセスとして実行する。出力先は実行ごとに分ける。

```powershell
julia --startup-file=no --history-file=no --project=. benchmark/runtime_current.jl .tmp/runtime-current/run1.csv .tmp/runtime-current/ir1
julia --startup-file=no --history-file=no --project=. benchmark/runtime_current.jl .tmp/runtime-current/run2.csv .tmp/runtime-current/ir2
julia --startup-file=no --history-file=no --project=. benchmark/runtime_current.jl .tmp/runtime-current/run3.csv .tmp/runtime-current/ir3
```

3. 既存Python環境で3プロセスの結果を集計する。

```powershell
python benchmark/runtime_summary.py .tmp/runtime-current/run1.csv .tmp/runtime-current/run2.csv .tmp/runtime-current/run3.csv .tmp/runtime-current/summary.csv
```

再測定時は新しいプロセスで3回実行し、Juliaのバージョン、起動オプション、CPU・OS、sourceと依存環境、反復数、各プロセスの結果、読込み時の診断を併せて保存する。

## 利用時の判断

Advice本体、引数情報の使い方、元の処理量を実際の用途へ合わせて比較する。小さい処理では追加のフレーム構築や呼出しが比率を大きくしやすく、計算量の多い処理では同じ追加時間でも比率が変わる。計測の刻みに近い差やプロセス間の変動だけから、高速化や一般的な「ゼロオーバーヘッド」を結論しない。

この測定は単一の開発環境と小さなworkloadに限る。I/O、並行実行、実アプリケーション全体の性能、ほかのAOP実装との速度差は測っていない。適用方法は[利用パターン](usage-patterns.md)、APIの制限は[Pointcutの対応範囲](pointcuts.md#対応範囲)と[Advice](advices.md)を参照する。

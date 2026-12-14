# 織込みの性能

[English](../en/weave-performance.md)

## 織込みの時間と割当

| ケース | 入力 | ASTノード | 選択数 | 測定単位 | 時間 ms | GCを除く ms | 割当 MiB | 1回あたり ms | 1回あたり MiB |
| :--- | :--- | ---: | ---: | :--- | ---: | ---: | ---: | ---: | ---: |
| `weaving_call_push` | `src/weaving`（78ファイル） | 44,990 | 130 | `weave` 1回 | 15.4 | 15.4 | 13.0 | 15.4 | 13.0 |
| `weaving_exec_all` | `src/weaving` | 44,990 | 520 | `weave` 1回 | 24.1 | 24.1 | 21.3 | 24.1 | 21.3 |
| `CSV_call_push` | CSV.jl（6ファイル） | 71,015 | 56 | `weave` 1回 | 25.0 | 25.0 | 18.5 | 25.0 | 18.5 |
| `CSV_exec_all` | CSV.jl | 71,015 | 718 | `weave` 1回 | 38.9 | 38.9 | 31.6 | 38.9 | 31.6 |
| `DataFrames_call_push` | DataFrames.jl（36ファイル） | 91,505 | 76 | `weave` 1回 | 31.5 | 31.5 | 24.2 | 31.5 | 24.2 |
| `DataFrames_exec_all` | DataFrames.jl | 91,505 | 1,292 | `weave` 1回 | 55.2 | 55.2 | 45.3 | 55.2 | 45.3 |
| `Optim_call_push` | Optim.jl（54ファイル） | 56,223 | 3 | `weave` 1回 | 16.3 | 16.3 | 13.9 | 16.3 | 13.9 |
| `Optim_exec_all` | Optim.jl | 56,223 | 644 | `weave` 1回 | 30.0 | 30.0 | 25.2 | 30.0 | 25.2 |
| `nested_20x10` | 合成（20×10の入れ子） | 421 | 200 | `weave` 1回 | 1.8 | 1.8 | 1.9 | 1.8 | 1.9 |
| `worst_select_all` | `src/weaving` | 44,990 | 9,038 | `weave` 1回 | 166.5 | 166.5 | 99.5 | 166.5 | 99.5 |
| `tools_preview_reuse` | `src/weaving` | 44,990 | 520 | `preview_weave` 5回 | 254.7 | 226.3 | 184.2 | 50.9 | 36.8 |
| `tools_select_reuse` | `src/weaving` | 44,990 | 520 | `select_joinpoints` 5回と整形1回 | 30.3 | 30.3 | 34.2 | 6.1 | 6.8 |

`*_call_push` は `push!` の呼出しに、`*_exec_all` はすべての名前付き関数の本体に、Beforeを織り込む。`worst_select_all` は、呼出し（ドット呼出しを除く）・関数定義・代入・参照・ループ・内包表記・module・structをすべて選ぶ。`nested_20x10` は入れ子の `identity` 呼出しを選ぶ。`tools_*` は、準備済みの入力を再利用してpreviewと選択を行う。

時間・GCを除く時間・割当は、測定単位ぶんの合計である。`weave` のケースは `weave` 1回、`tools_preview_reuse` は `preview_weave` 5回を測る。`tools_select_reuse` は `select_joinpoints` 5回と、最後の結果のoccurrence一覧を文字列にする1回の整形である。1回あたりの値は、合計を `weave`・`preview_weave`・`select_joinpoints` の呼出し回数で割ったものであり、`tools_select_reuse` では整形の費用も5回に割り振られる。測定CSVでは `ops_per_sample` が呼出し回数、`ms_per_operation` と `bytes_per_operation` が1回あたりの値である。

組込みのPointcutだけを使うケースは、ASTを1回たどる中で選択する。`PointcutXPath` を使う `worst_select_all` と、検査用の `tools_*` は、XMLの索引を作る。

入力の `src/weaving` は固定した複製である。

| ライブラリ | 測定時点で最新のリリース |
| :--- | :--- |
| [CSV.jl](https://github.com/JuliaData/CSV.jl) | 1.3.0 |
| [DataFrames.jl](https://github.com/JuliaData/DataFrames.jl) | 1.8.2 |
| [Optim.jl](https://github.com/JuliaNLSolvers/Optim.jl) | 2.3.2 |

## 読込みと初回の織込み

`using AspectWeaver` は0.16秒だった。新しいプロセスで最初に `src/weaving` を織り込む時間は0.08–0.09秒、続けてDataFramesを初めて織り込む時間は0.04秒だった（各3プロセス）。2回目以降は上の表の値に近い。

## 測定条件と再現

Windows x86_64、AMD Ryzen 9 7950X、Julia 1.13.1、スレッド数1で測った。各ケースを3回warm-upしてから9回測り、これを新しいプロセスで3回繰り返した。表の値は全27試行の中央値である。測定コードは [benchmark/weave_source.jl](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/benchmark/weave_source.jl)、手順と入力の詳細は [benchmark/README.md](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/benchmark/README.md) にある。

```sh
julia --startup-file=no --project=. benchmark/weave_source.jl out.csv --weaving-src <固定したsrc/weaving>
```

この測定は単一の開発環境での値である。GCを含む時間は、試行中にGCが起きるかどうかで、プロセスごとに変わる。

# AspectWeaverの開発手順

[English](../en/development.md)

開発者はローカルで依存関係を解決し、通常のプリコンパイルとテストで変更を確認する。

## 開発環境

JuliaとGitを用意する。パッケージの宣言上の対応範囲はルートの `Project.toml`、実際のCI対象は `.github/workflows/CI.yml` に記載されている。対応範囲を変更するときは、両方の設定と、文書環境の `Project.toml`、READMEの宣言を揃える。

### 対応版の確認

CIの必須テストは、Windows／LinuxそれぞれのJulia 1.10、1.11、1.12と通常リリース（setup-juliaの `1`）である。先行版 `pre` は独立した参考ジョブで、docsは通常リリースで検証する。ローカルでも、各Juliaで次を実行できる。

```sh
julia --startup-file=no scripts/check_compatibility.jl
```

このスクリプトはManifestのない一時projectを作り、作業ツリーをdevelopして依存解決、通常プリコンパイル、全テストを実行する。Juliaupなら `julia +1.10` と `julia +release` を使い分ける。

## Juliaの検証

リポジトリのルートから次を実行する。読込みに失敗した場合は、テストより先に依存関係とプリコンパイルのエラーを確認する。

依存を初めて用意するときは最初のコマンドを使う。依存を解決済みの環境では、2つ目のコマンドで読込みを確かめてから必要なテストを実行する。3つ目の全テストは、変更全体を確かめるときに使う。

```powershell
julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()'
julia --startup-file=no --project=. -e 'using AspectWeaver'
julia --startup-file=no --project=. -e 'using Pkg; Pkg.test()'
```

変換処理を修正するときは、元コードと変換後コードを別の初期状態で実行する。戻り値だけでなく、例外、変数や配列の更新、副作用の回数と順序も確認する。

局所的な変更では、変更した挙動の回帰ファイルを実行する。掲載例だけなら次のコマンドで確かめられる。文書のリンクや説明だけを変えた場合は、影響する文書を確かめ、Documenterで検証する。

```powershell
julia --startup-file=no --project=. -e 'using AspectWeaver, Test; include("test/examples.jl")'
```

### 局所テストグループ

変更の影響に合わせて、既存のテストグループを個別のJuliaプロセスで実行する。まず一覧を確認する。

```powershell
julia --startup-file=no --project=. test/run_group.jl --list
```

カタログ上のグループは `api`、`selection`、`call-execution`、`ref-assignment`、`registration-state`、`docs-examples`、`tools`、`performance`、`integration` である。各グループは `test/catalog.jl` で定義し、`test/test_catalog.jl` が全テストの重複・欠落を検査する。対象を次のように実行する。

```powershell
julia --startup-file=no --project=. test/run_group.jl call-execution
```

各グループは `test/helpers.jl` と `test/fixtures/semantics.jl` を共通で読み込む。該当するグループだけで影響範囲を判断できない場合は、必要な追加テストを別のプロセスで実行する。グループ実行は `Pkg.test()` 全体の代替ではない。

### グループの並列実行

全グループを短時間で流すには、`test/run_parallel.jl` を使う。各グループを `test/run_group.jl` として別のJuliaプロセスで同時に実行し、最初に `test/test_catalog.jl` のカタログ検査を行う。実行するファイルは `Pkg.test()` と同じで、プロセスが分かれる点だけが違う。

```powershell
julia --startup-file=no --project=. test/run_parallel.jl --jobs 4
```

`--jobs N` は同時に走らせるプロセス数（省略時はCPUスレッド数の半分、最大4）、`--log-dir DIR` はグループごとのログの置き場所（省略時は一時ディレクトリ）である。グループ名を並べると、その群だけを実行する。`Pkg.test()` と同じく `--check-bounds=yes` を既定で渡し、`-O1` などの他のフラグは各プロセスのJuliaに渡す（値を取るフラグは `-t4` や `--threads=4` のように、グループ名と区別できる形で書く）。`performance` グループは最適化レベルを前提にするので、`-O1` を渡すときはその群を除くか、結果を性能の証拠にしない。失敗したグループがあれば終了コードは1になり、要約がそのログの末尾を示す。壁時計時間はおおむね最長のグループの時間になる。

## 織込みの有限範囲検証

Introduction の衝突判定を変更したら Alloy の検査を、Call の Around や `proceed` の引数評価を変更したら変換検証を実行する。リリース候補ではタグを付ける前に両方を実行する。`vX.Y.Z` タグを push すると GitHub Actions でも両方が動く。通常の Julia テストでは、`registration-state` グループが Alloy の保存済みの例を、`call-execution` グループが変換検証の回帰例を再生する。

### Introduction の衝突判定

リポジトリのルートで Julia の依存を準備する。以下は sh の例である。検証には Julia 1.13.1、Python 3.14、JDK 21 を使う。[Julia の配布元](https://julialang.org/downloads/)、[Python の配布元](https://www.python.org/downloads/)、[JDK 21 の配布元](https://adoptium.net/temurin/releases/?version=21)

```sh
julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate()'
work=$(mktemp -d)
curl -fL -o "$work/alloy.jar" https://github.com/AlloyTools/org.alloytools.alloy/releases/download/v6.2.0/org.alloytools.alloy.dist.jar
python formal/alloy/check.py --jar "$work/alloy.jar" --output "$work/results"
```

検査スクリプトは Alloy 6.2.0 の配布 JAR の SHA-256（`6b8c1cb5bc93bedfc7c61435c4e1ab6e688a242dc702a394628d9a9801edb78d`）を照合してから SAT4J を起動する。`--output` には未作成のディレクトリを指定する。ここに各判定のログ、反例を含む XML、再生用の Julia 入力が残る。

探索範囲は2つの対象型、2つのメソッド名、7つの位置引数シグネチャである。この28通りの組み合わせについて、既定引数の有無を含む68種類の宣言形を扱う。元の定義は0〜2件、順序付きの導入候補は0〜3件とする。通常の3例は SAT、衝突規則に対する3つの検査は UNSAT が期待値である。既定引数を省略した短いシグネチャを見落とす変異には反例が1件見つかる（SAT）。スクリプトは SAT の4例を実際の `weave` で再生し、受理または拒否の理由を照合する。判定や再生結果が期待値と異なると失敗する。

### Call Around の変換検証

`lake` を PATH に追加し、`lean-toolchain` が指定する Lean 4.36.0 を使う。リポジトリのルートから次を実行する。モデルのプロジェクトは `formal/lean/` にある。[Lean の導入手順](https://lean-lang.org/install/)

```sh
(cd formal/lean && lake build && lake exe trustcheck && lake exe trustcheck --fixtures TrustCheckFixtures) &&
julia --startup-file=no --project=. formal/translation-validation/run.jl
```

1か所の Call に Around を1層適用し、位置引数を1個または2個、`proceed` を0〜2回とする。引数評価や呼出し先が例外を送出する場合を含む21通りについて、Lean の参照結果、`weave` が生成した構文木の解釈結果、Julia での実行結果を照合する。値とイベントは型も照合する。例えば参照結果が整数 `1` なら、Juliaが真偽値 `true` を返すと不一致になる。イベントの列から評価回数と順序を確かめる。C11 の変異では戻り値は6のまま、引数評価が1回から2回に増える。

Julia 1.10.12の遅い名前解決では、検証器は生成されたタプルへの引数の保存と、その展開を解釈する。1.13.1では呼び出しに直接渡す引数を解釈する。どちらの構文でもC11の変異は同じ引数の評価を2回に増やす。

合格時は `normal pass=21 mismatch=0 unknown=0 total=21`、`C11 mutation detected=true`、`unknown controls passed=true` が出る。通常例が食い違う、変異の反例が消える、必須例に未対応の構文がある、探索の上限に達する、のいずれかで失敗する。上限による失敗は末尾に `--fuel 0` を付けて再現できる。保証の範囲はここで列挙した入力と、検証器が解釈する構文に限られる。

Windows で両検査を並行して実行したとき、Alloy の判定と Julia での再生は約71秒、Lean の初回ビルドと信頼性検査は約63秒、ビルド後の変換検証は約38秒かかった。ツールの取得と依存の準備にかかる時間は含まない。

## 文書の確認

利用者向けの本文は、言語ごとに `docs/src/ja/` と `docs/src/en/` に置く。文書の入口は `docs/README.md` である。

日本語、コード例、ローカルリンク、コマンドを確認する。ビルドとdoctestは、リポジトリルートで次のように実行する。

```sh
julia --project=docs -e 'using Pkg; Pkg.develop(path=pwd()); Pkg.instantiate()'
julia --project=docs docs/make.jl
julia --project=docs -e '
using AspectWeaver, Documenter
DocMeta.setdocmeta!(
    AspectWeaver, :DocTestSetup, :(using AspectWeaver); recursive=true)
doctest(AspectWeaver)
'
```

`docs/make.jl` は `docs/src/` を直接読み込み、HTMLを `docs/build/` に出力する。通常はビルドとdoctestだけを行い、公開しない。公開するのは、`ASPECTWEAVER_DEPLOY=true` を明示したCIに限る。

## パッケージ内のmoduleへの追加

| 名前空間 | moduleのファイル | 追加する機能 |
| :--- | :--- | :--- |
| `AspectWeaver` | `src/AspectWeaver.jl`、`src/api/` | 子moduleとAPIのexportを読み込むだけ |
| `AspectWeaver.Weaving` | `src/weaving/Weaving.jl` | 織込み・選択条件・Advice・診断・設定と登録。実装は責務ごとに `src/weaving/` 以下へ置く |
| `AspectWeaver.Tools` | `src/tools/Tools.jl` | 保存した選択結果やpreviewを調べる機能、候補生成、表示 |

`Tools` は `Weaving` の型と関数を使い、`Weaving` は `Tools` に依存しない。共有するコアの型をTools側で再定義すると元の型とは別の型になるため、`Weaving` の定義をimportして使う。同じパッケージ内の兄弟moduleは相対importで参照する。次は `AspectWeaver.Tools` 内に記述する配置例で、単独実行するコードではない。

```text
using ..Weaving: Pointcut, Aspect
import ..Weaving: to_xpath
# to_xpathへメソッドを追加する場合は、importした元の関数を拡張する。
```

子moduleは親の名前を自動では引き継がない。相対名とimportの規則は[公式マニュアルのsubmoduleと相対パス](https://docs.julialang.org/en/v1/manual/modules/#Submodules-and-relative-paths)を参照する。

新しいファイルとAPIは、次の規則で追加する。

- 所有moduleのファイルから一度だけincludeし、依存する定義の後に読み込む。Juliaではinclude先のファイル名とmodule名は独立している（[公式マニュアルのコード読込みの定義](https://docs.julialang.org/en/v1/manual/code-loading/#Definitions)）
- 公開する名前は所有moduleで明示的にexportする。`src/api/public.jl` は、`Weaving` と `Tools` がexportする名前をすべて同じ束縛のままルートからexportし、文書で案内する非公開の修飾名は `src/api/compat.jl` で維持する。トップの `src/AspectWeaver.jl` は子moduleとこの2ファイルを読み込むだけである
- 関数を包む別の関数や型の複製で互換のAPIを作ると同じ束縛を保てないため、定義元を再利用する

## 関連文書

- 各部の役割と依存の向き: [パッケージ内のmodule構成](modules.md)、[AspectWeaverの仕組み](architecture.md)
- 現在のAPIと制約: [公開APIと対応表](api.md)と各利用ガイド

性能を変更するときは固定ベンチマーク（`benchmark/README.md`）を使い、時間と割当量を比較する。

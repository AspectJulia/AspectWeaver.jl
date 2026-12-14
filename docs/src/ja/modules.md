# パッケージ内のmodule構成

[English](../en/modules.md)

AspectWeaverを利用・拡張するときは、織込みのAPIを `AspectWeaver.Weaving`、調査のAPIを `AspectWeaver.Tools` から選べる。ルートの `using AspectWeaver` と `AspectWeaver.weave` などの参照も利用できる。

## 名前空間と役割

| 名前空間 | 定義する機能 |
| :--- | :--- |
| `AspectWeaver` | パッケージの読込み、子moduleの読込み、既存APIの明示的なimportとexport |
| `AspectWeaver.Weaving` | Pointcut・Advice・JoinPoint、Aspect・Introduction、設定・診断、織込み・登録・ソース読込み、設定snapshotとAspectBundle |
| `AspectWeaver.Tools` | 選択・部分対応検査・準備済み入力、preview・表示・診断要約、Pointcut候補生成、パス表示、元のコードと織込み後の動作の比較 |

`Weaving` と `Tools` は同じAspectWeaverパッケージ内のJuliaのsubmoduleである。パッケージ名・UUID・依存関係は共通で、別のパッケージとして追加する手順はない。`using AspectWeaver.Weaving` でもパッケージの入口を読み、`Tools` を含む構成全体をロードする。

たとえば、設定snapshotの作成・filter・並べ替えと `weave(snapshot)`、`AspectBundle` による合成と登録は `Weaving`、そのsnapshotによる `preview_weave` は `Tools` にある。

## 必要なAPIだけを取り込む

次の例は、織込みのAPIを `AspectWeaver.Weaving`、調査のAPIを `AspectWeaver.Tools` から取り込む。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore, weave
using AspectWeaver.Tools: select_joinpoints, preview_weave, render_preview

input = quote
    events = Symbol[]
    value = identity(7)
    (value, events)
end
pc = PC(:call_function; pattern=:identity)
aspect = Aspect(pc, @AdviceBefore(_ -> :(() -> push!(events, :before))))
selection = select_joinpoints(input, pc)
preview = preview_weave(input, [aspect])
output = weave(input, [aspect])
@assert length(selection.occurrences) == 1
@assert preview.summary.applied_count == 1
@assert Core.eval(Module(:ModuleGuideWoven), output) == (7, [:before])
@assert Core.eval(Module(:ModuleGuidePreview), preview.after) == (7, [:before])
println(render_preview(preview; view=:generated))
```

```text
Generated (AST display):
$(Expr(:toplevel, :(events = Symbol[]), :(value = begin
          begin
              begin
                  ((()->begin
                          $(Expr(:meta, :inline))
                          push!(events, :before)
                      end))()
                  identity(7)
              end
          end
      end), :((value, events))))
```

この例は、`preview_weave` が作ったASTを明示的に `Core.eval` して、値とAdviceの効果を確かめている。各APIが実行する処理は[調査APIが実行する処理](debugging.md#調査APIが実行する処理)を参照する。

## 修飾名とルートAPIの互換性

ルートの `AspectWeaver` のAPIは、`AspectWeaver.Weaving`・`AspectWeaver.Tools` で定義された型・関数・マクロと同じ束縛である。`import AspectWeaver` で取り込めば、各APIを修飾名でも呼べる。マクロの短縮aliasも同じくルートから参照できる。exportしていない次の関数は、`AspectWeaver.to_xpath` のように修飾して呼ぶ。

| 関数 | 動作 |
| :--- | :--- |
| `to_xpath(pointcut)` | Pointcutを、同じjoinpointを選ぶXPathの文字列にする（[XPath文字列へ変換する](pointcuts.md#XPath文字列へ変換する)） |
| `extract(expr)` | 式を、joinpointの種類を表すnodeに分類する |
| `to_xml(node)` | `extract` が返したnodeを、索引のXML要素にする。`to_xml(AspectWeaver.extract(:(f(1))))` は `<call name="f" argc="1"/>` になる |

定義元はsubmoduleのままである。たとえば `parentmodule(AspectWeaver.Aspect)` は `AspectWeaver.Weaving` で、型・関数の表示、stack trace、シリアライズされた型のパスにもこのmodule名が現れる。

このほか、`AspectWeaver.Advices`、`AspectWeaver.PointcutExecutionFunction`、`AspectWeaver.pointcut_source` もルートから修飾名で参照できる。内部実装は定義元のモジュールから参照する。

## 関数を追加・拡張する場所

外部のmoduleから既存の関数へメソッドを追加するときは、`import AspectWeaver.Weaving: to_xpath` のように対象の関数を明示的にimportする。既存の `AspectWeaver.to_xpath` と同じ関数を拡張するため、ルート経由の呼出しにもそのメソッドが使われる。パッケージ内へ機能を追加する場所は[開発ガイド](development.md#パッケージ内のmoduleへの追加)を参照する。

## Aspectを提供するユーザーmodule

Pointcutで選択する `module` 宣言と、AspectBundleを提供するユーザーのmoduleは、Aspectの対象や提供元を表す。パッケージの実装を分ける `Weaving`・`Tools` とは役割が異なる。moduleの選択は[Pointcutガイド](pointcuts.md)、名前付きPointcutとAspectの共有は[moduleでの再利用](aspect-bundles.md)を参照する。

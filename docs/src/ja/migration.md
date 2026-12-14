# AspectJuliaからの移行

[English](../en/migration.md)

旧名は **AspectJulia** である。論文などで `using AspectJulia` を使う既存のコードには、互換パッケージ `AspectJulia`（[パッケージ定義](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/lib/AspectJulia/Project.toml)）を用意している。このパッケージはAspectWeaverの公開名をすべて同じ定義のまま再exportするため、既存のコードを引き続き実行できる。新しいコードでは `using AspectWeaver` を使う。旧URL `github.com/AspectJulia/AspectJulia` はこのリポジトリへ転送される。

AspectWeaverがGeneralへ登録されるまでは、先に `Pkg.add(url = "https://github.com/AspectJulia/AspectWeaver.jl")` で本体を追加してから、次のコマンドで互換パッケージを追加する。

```sh
julia -e 'using Pkg; Pkg.add(url = "https://github.com/AspectJulia/AspectWeaver.jl", subdir = "lib/AspectJulia")'
```

## AspectJulia時代との違い

既存のコードを書き換えるときは、次の違いに注意する。

- AspectJulia時代の `@AdviceAround` は変換時のAST置換で、現在は `@AdviceRewrite` である。現在の `@AdviceAround` は、実行時に `proceed` を受け取るAdvice（[Advice](advices.md)）。
- WithArgsの既定の形式は、型を保持する `:typed` である。AspectJulia時代のVector／Dictの形式を使う場合は、`@AdviceBeforeWithArgs :mutable (jp -> ...)` のように `:mutable` を明示する（[型を保持する引数情報](calls.md#型を保持する引数情報)）。
- callのWithArgs／Aroundは、渡した入力から評価順を確定できるかを検査する。断片を一律に完全入力と宣言せず、束縛・代入・captureを含む入力を用意する。確認できないcallは、strictでは停止し、`strict=false` ではそのcallへのAdviceを外して位置付きの診断 `:unsupported` を残す（[拒否理由と回避策](diagnostics.md#callの評価順を確定できない場合)）。
- 型と関数の定義元は `AspectWeaver.Weaving` などのsubmoduleである。AspectJulia時代の表示文字列や、シリアライズされた型のパスとの一致は保証しない。
- 織込み対象のソースに書いた `AspectJulia.@useasp` と `AspectJulia.Weaving.@useasp` も、`include_weaved` のマーカーとして認識する。

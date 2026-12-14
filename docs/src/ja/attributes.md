# 属性タグ

[English](../en/attributes.md)

`@attr tracked f(1)` は呼出しに `tracked` タグを付ける。タグは照合用のメタデータであり、実引数や実行結果には含まれない。通常のcallPointcutでも選択でき、この例の位置引数は1個となる。

タグを重ねるには `@attr tracked @attr second f(1)` と書く。同じタグを重複して付けても一つとして扱う。タグは空白を含まないSymbolで指定する。タグを付ける対象は式に限る。裸の変数名やリテラルを対象にした形（`@attr tracked x`）、対象のない形（`@attr tracked`）、引数の多すぎる形は、`ArgumentError` となる。

タグで呼出しを絞るには、`Tagged` 条件を加える。

```julia
using AspectWeaver
pc = PC(:call_function) & Tagged(:tracked)
```

`Tagged(:tracked)` はタグ一つの完全一致で照合する。`tracked_extra` には一致せず、複数タグの中の `tracked` には一致する。名前や範囲の条件も加える例は[Pointcutの条件合成](pointcuts.md#条件を組み合わせる)を参照。

XMLの `attr` 属性は、タグを初出順で空白区切りにした文字列となる。単一タグは `//call[@attr='tracked']` で照合できる。複数タグを含めて `tracked` の有無を調べるには、次のXPathも使える。

```julia
using AspectWeaver
@PointcutXPath("//call[contains(concat(' ', @attr, ' '), ' tracked ')]")
```

## 予約された修飾名

織り込みは展開前の `@attr` をAST上で読む。このとき修飾名 `AspectWeaver`、`AspectJulia` とそれぞれの `Weaving` サブモジュール（`AspectWeaver.Weaving`、`AspectJulia.Weaving`）は予約名として扱い、評価先のモジュールで実際に何を指すかは解決しない。`weave` でも `@weave` でも同じである。そのため、これらの名前のユーザーモジュールが独自の `@attr` を定義していても、`AspectJulia.@attr tracked f(1)` はAspectWeaverの属性タグとして読まれ、ユーザーのマクロは実行されない。

独自のマクロを実行するには、予約名を通さずに呼び出す。次の形なら呼出しはユーザーコードとして残り、評価時に展開される。タグとしては読まれないため、`Tagged` には一致しない。

- 別の名前のモジュールに定義する（`UserAttr.@attr`）。
- 別名で取り込む（`import .AspectJulia as UserAttr` の後の `UserAttr.@attr`、`using .AspectJulia: @attr as @userattr` の後の `@userattr`）。
- ASTを生成する場合は、ユーザーのモジュールを指す `GlobalRef` をマクロ名にする。

修飾のない `@attr` もAspectWeaverの属性として読むため、`using .AspectJulia: @attr` で同じ名前のまま取り込む形では回避できない。

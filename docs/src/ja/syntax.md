# ASTの構文対応

[English](../en/syntax.md)

AspectWeaverは入力の構文木からjoinpointの索引をXMLとして作り、Pointcutはこの索引から位置を選ぶ。このページの表は、Juliaの構文がどのXML要素になるか（対象自身）と、その内側の式を選択の対象として探索するか（内部の式）を示す。`@PointcutXPath` を書くときと、ある構文が選ばれない理由を調べるときに使う。専用のPointcutで選べる構文は[Pointcutの種類](pointcuts.md#Pointcutの種類)を参照する。

XPathは構文に対して照合する。関数のdispatchや型推論は行わない。

入力から作られるXMLの要素は `select_joinpoints` の結果の `path` で確かめられる。

```julia
using AspectWeaver

code = quote
    total = add(1, 2)
end
paths = [o.path for o in select_joinpoints(code, @PointcutXPath("//assign | //call")).occurrences]
@assert paths == ["/assign[@name='total']", "/assign[@name='total']/call[@name='add'][@argc='2']"]
```

| 構文 | 対象自身 | 内部の式 |
| :--- | :--- | :--- |
| 通常・更新代入 | `assign` / `assign[@op]` | 左辺の参照と右辺を探索 |
| `Vector{UInt8}[EMPTY_BYTES, col.extra, col.adopted...]` など、基底が `T{...}` の非空 `:ref` | 外側の参照joinpointなし（型付き配列の構築と区別できないため）。`T{X}.x` も参照joinpointにしない | 型式・要素・splat元などの内部を1回ずつ探索。元ASTを保持 |
| `factory().field`、`factory()[i]`、`(a, b)[1]` など、基底が変数名でない参照 | `name` 属性のない `ref`。代入の左辺では `name` 属性のない `assign` | 基底の式を探索する。基底の式のjoinpointは `ref`／`assign` の子になる |
| `T[x, ys...]` など、基底がSymbolの非空 `:ref` | 名前 `T` の参照として選択 | 型名か変数名かを評価せず、構文だけで扱う |
| `r[]`、`Int[]`、`f()[]` など、添字のない `:ref` | 通常はjoinpointなし。`index_count = 0` を指定した `:reference_array` を含む選択のindexでだけ `zeroref`（[Pointcut](pointcuts.md)の `Pointcut` factory） | 基底の式を探索 |
| `x && y`、`x \|\| y`、`a < b <= c`（ドットなし） | 通常はjoinpointなし。`:short_circuit`／`:chained_comparison` を含む選択のindexでだけ `shortcircuit`（`op` 属性）／`comparison`（[Pointcut](pointcuts.md)の短絡評価と連鎖比較の選択） | 被演算子を探索。被演算子の要素は新しい要素の子になる |
| `f.(xs)`、`xs .+ ys` | `call[@parallel='true']`。ドット付き演算子の名前は `+` などドットを外した形 | 引数を探索。融合途中の式は選べるがAdvice適用は拒否 |
| `dest .= rhs`、`dest .+= rhs` | `assign[@parallel='true']`。更新代入では `op` も保持 | 左辺の参照と右辺を探索。Adviceは式全体に適用 |
| function、短縮定義、where、戻り値型注釈 | 本体を`function`として選択 | signatureを除き本体を探索 |
| 名前付き関数のsignatureにある引数の既定値 | 通常はjoinpointなし。`:default_argument` を含む選択のindexでだけ、`function` の子の `defaultarg`（`owner`・`name`・`keyword`・`position` 属性。[Pointcut](pointcuts.md)の引数の既定値の選択） | 既定値の式は探索しない |
| 修飾されたmethod名 | `LocalMethods.work`という名前の`function` | 本体を探索 |
| parametric structと継承 | 基底名による`struct` | 宣言本体と内部methodを探索 |
| 内包表記・generator | generatorを`for`として選択 | 本体と各rangeを1回ずつ探索 |
| macro定義 | 宣言全体を`macro`として選択 | macro本体を探索。内部callのAdviceはmacro展開時に実行 |
| macro呼出し | `macrocall` | 引数の構文を探索。任意macroの展開結果は探索しない |
| `function f end`（メソッドのない宣言） | 対象なし | 探索しない。strictでも診断しない |
| lambda、do、`function (args) ... end`、`function(x...) ... end` | lambdaと無名の`function`はexecution Adviceに対応。sole varargsも無名関数として扱う。doは外側の`call`と無名`function`の本体を索引化 | lambda本体と呼出し引数を探索。引数リスト（既定値の式を含む）は`function`のsignatureと同じく探索しない |
| `@. @view(Id[idxs]) = scale * true` など、左辺がmacro呼出しの代入 | 代入joinpointなし。macro呼出しは`macrocall`として選択 | 元のmacro構文を保持して内部を探索。raw `@.` 内部への実Advice適用は拒否。`expand_dot_macro=true` では `@.` を展開してから探索 |
| let・forの変数、generatorのrange、`global`／`local`／`const`宣言、名前付きタプルの要素 | `=` は束縛の宣言で、`assign`として選択しない | 左辺は探索しない。右辺の値は通常のコードとして探索する |
| quote、inert | 対象なし | 引用されたコードは探索しない |
| block、try、ifなどのコンテナ | 対象なし | 各子を1回ずつ探索 |

macro定義には宣言全体を受け取る`AdviceAround`などの構文変換を適用できる。macroを呼ぶたびにAdviceを実行するには本体のcallを選択する。宣言全体へのBefore/Afterは宣言の評価に作用するため、macro実行のフックとしては使わない。

基底の式にある呼出しはXMLで `ref` の子になるため、`/call` のような子の軸で呼出しを選ぶXPathは、`//call` や `//ref/call` のように書き換える必要がある。typed hcat・vcat・ncat・typed comprehensionも内部を探索するコンテナとして扱う。

macro左辺の代入では、`@. @view(...) = ...` を囲む名前付き関数へのAdviceは適用できる。`@.` の制限は[broadcastの選択とAdvice](pointcuts.md#broadcastの選択とAdvice)を参照。

更新代入は`+= -= *= /= //= \= ^= ÷= %= |= &= ⊻= <<= >>= >>>=`を扱う。評価順は[参照と代入](references.md)、ドット付き更新代入は[broadcastの選択とAdvice](pointcuts.md#broadcastの選択とAdvice)を参照。

独自のjoinpointを持たないAST headは透過的なコンテナとして内部を探索する。対応するjoinpointとして認識した定義・代入・loopの形が不正または未対応の場合は`ArgumentError`を送出する。たとえば、call形式・引数タプル形式・メソッドのない宣言以外の関数signatureや、Symbol・curly・継承形式以外のstruct名は診断する。calleeや引数の制約は[calls](calls.md)と[signatures](signatures.md)も参照。

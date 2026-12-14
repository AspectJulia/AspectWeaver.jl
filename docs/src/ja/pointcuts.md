# Pointcutの選択

[English](../en/pointcuts.md)

PointcutはAdviceを加えるjoinpointを選ぶ値である。構文の種類（呼出し、関数本体、代入など）と名前で選び、条件と合成で絞り込む。選択は織込み時に、書かれた構文に対して行う。実行時に選ばれるメソッドや値の型は見ない。実行時の値で絞る場合は[実行時の条件](#実行時の条件)を使う。

このページは次の順に説明する。

1. [Pointcutの種類](#Pointcutの種類)：選べる構文、名前の照合、選択の確かめ方
2. [`Pointcut` factory](#Pointcut-factory)：種類ごとの引数と、macro・無名関数・broadcastの選択
3. [条件を組み合わせる](#条件を組み合わせる)：名前、タグ、範囲、ソースの位置、実行時の値による絞り込み
4. [Pointcut同士を組み合わせる](#Pointcut同士を組み合わせる)：和、積、差
5. [文字列として保存して読み戻す](#文字列として保存して読み戻す)
6. [対応範囲](#対応範囲)：選べない構文と、選べてもAdviceを適用できない構文

## Pointcutの種類

Pointcutの書き方は3つあり、どれも同じjoinpointを選ぶ。

```julia
using AspectWeaver

code = :(load_item(1))
by_macro = @PointcutCallFunction(:load_item)
by_factory = PC(:call_function; pattern = :load_item)
by_xpath = @PointcutXPath("//call[@name='load_item']")
for pc in (by_macro, by_factory, by_xpath)
    @assert length(select_joinpoints(code, pc).occurrences) == 1
end
```

| 書き方 | 特徴 |
| :--- | :--- |
| 専用マクロ `@PointcutCallFunction(:f)` | 短く書ける。書いた場所のファイルと行を、診断用の宣言位置として記録する |
| factory `PC(:call_function; pattern = :f)` | 設定をkeywordで渡す。専用マクロのない種類も作れる（[`Pointcut` factory](#Pointcut-factory)） |
| XPath `@PointcutXPath("//call[@name='f']")` | 構文木を表すXMLの要素を直接選ぶ。XMLの形は[ASTの構文対応](syntax.md)と[仕組み](architecture.md#XML索引での選択)にある |

専用マクロは次のとおりである。引数のうち、名前以外は省略できる。

| マクロ | 引数 | 選ぶ構文 | 選ぶコードの例 |
| :--- | :--- | :--- | :--- |
| `@PointcutCallFunction(name, argc)` | 名前、位置引数の個数 | 関数の呼出し。演算子の呼出しとbroadcastを含む | `f(x)`、`x + y`、`f.(xs)` |
| `@PointcutExecutionFunction(name, args)` | 名前、[引数条件](signatures.md) | 名前付き関数の本体 | `function f(x) ... end`、`f(x) = ...` |
| `@PointcutExecutionArrow(args)` | 引数条件 | `->` で書いた関数の本体 | `x -> x + 1` |
| `@PointcutExecutionAnonymousFunction(args)` | 引数条件 | `function` で書いた無名関数の本体 | `function (x) ... end` |
| `@PointcutExecutionDoBlock(args)` | 引数条件 | doブロックの本体 | `map(xs) do x ... end` |
| `@PointcutAssignment(name, type)` | 名前、左辺の型注釈 | 代入。配列要素・fieldへの代入と更新代入を含む | `x = 1`、`x::Int = 1`、`x += 1` |
| `@PointcutAssignmentArray(name)` | 名前 | 配列要素への代入 | `a[i] = v` |
| `@PointcutAssignmentStruct(name)` | 名前 | fieldへの代入 | `obj.field = v` |
| `@PointcutUpdateAssignment(name, op)` | 名前、演算子 | 更新代入 | `x += 1`、`a[i] *= 2` |
| `@PointcutReference(name)` | 名前 | 添字とfieldの読出し | `a[i]`、`obj.field` |
| `@PointcutReferenceArray(name)` | 名前 | 添字の読出し | `a[i]` |
| `@PointcutReferenceStruct(name)` | 名前 | fieldの読出し | `obj.field` |
| `@PointcutFor(iterc)` | range節の個数 | forループ | `for i in xs ... end` |
| `@PointcutGenerator(iterc)` | range節の個数 | generator式と内包表記 | `(f(i) for i in xs)`、`[f(i) for i in xs]` |
| `@PointcutModule(name, notbare)` | 名前、baremoduleでないこと | moduleの定義 | `module M ... end` |
| `@PointcutStruct(name, mutable)` | 名前、mutableであること | structの定義 | `struct S ... end` |
| `@PointcutXPath(xpath)` | XPathの文字列 | XMLの要素 | — |

- 呼出し（call）と関数本体の実行（execution）は別のjoinpointである。`@PointcutCallFunction(:f)` は `f(1)` と書かれた箇所を選び、Adviceは呼出し元の位置で働く。`@PointcutExecutionFunction(:f)` は `f` の定義を選び、Adviceは `f` をどこから呼んでも本体の実行時に働く。織込みに渡したコードの中に、呼出しがあるか定義があるかで使い分ける。
- 代入、参照、module、structの名前は、基点の変数や宣言の名前である。`obj.field` と `a[i]` では、field名や添字ではなく `obj` と `a` を照合する。
- 単独の変数名（`x`）やリテラルはjoinpointにならない。
- macroの呼出しと定義、短絡評価、連鎖比較、引数の既定値には専用マクロがなく、`PC(:macro_call)` などのfactoryで選ぶ。

マクロごとの詳しい規則と、選べる22種類の一覧は[`Pointcut` factory](#Pointcut-factory)にある。

### 名前の照合

名前は、渡す値の型で照合の方法が変わる。

| 渡す値 | 照合 | 例 |
| :--- | :--- | :--- |
| Symbol | 名前全体の一致 | `:load_item` は `load_item` だけを選ぶ |
| String | 部分一致 | `"load"` は `load_item` と `reload` を選ぶ |
| `NamePrefix("load")` | 前方一致。factoryの `pattern` か `&` で指定する | `load_item` を選び、`reload` を選ばない |
| `nothing`、またはfactoryで `pattern` を省略 | 名前の制約なし | その種類のjoinpointをすべて選ぶ |

```julia
using AspectWeaver

code = quote
    load_item(1)
    reload(2)
    save_item(3)
end
selected(pc) = length(select_joinpoints(code, pc).occurrences)
@assert selected(@PointcutCallFunction(:load_item)) == 1   # Symbol：名前全体の一致
@assert selected(@PointcutCallFunction("load")) == 2       # String：部分一致
@assert selected(PC(:call_function; pattern = NamePrefix("load"))) == 1
@assert selected(PC(:call_function)) == 3                  # 名前の制約なし
```

照合するのは、コードに書かれた名前である。別名や `import` による束縛は解決しない。`Storage.load_item(1)` のように修飾した呼出しの名前は基点の `Storage` になる（[WithArgsを使う呼出しAdvice](calls.md)の表）。

### 絞り込みと組合せ

種類と名前で選んだPointcutは、条件と合成でさらに絞り込める。

| 書き方 | 意味 | 参照先 |
| :--- | :--- | :--- |
| `pc & Tagged(:tracked)` | `@attr tracked` の印を付けた位置に絞る | [属性タグ](attributes.md) |
| `pc & Within(scope)` | `scope` が選ぶ関数やmoduleの内側に絞る | [関数やmoduleの内側を選ぶ](#関数やmoduleの内側を選ぶ) |
| `pc & AtSource(path; first_line, last_line)` | ソースのファイルと行で絞る | [ソースのファイルと行で絞る](#ソースのファイルと行で絞る) |
| `pc & RuntimeArgs(:String)`、`pc & CFlow(entry)` | 実行時の引数の型や、実行中の呼出し経路で絞る | [実行時の条件](#実行時の条件) |
| `a \| b`、`a & b`、`Except(a, b)` | 2つのPointcutの和、積、差 | [Pointcut同士を組み合わせる](#Pointcut同士を組み合わせる) |

条件の一覧は[条件を組み合わせる](#条件を組み合わせる)にある。

### 選択を確かめる

Adviceを付ける前に、Pointcutが選ぶ位置を確かめられる。`select_joinpoints(code, pc)` は、Adviceのgeneratorを呼ばずに選択だけを行う。結果の `occurrences` は選んだ位置（occurrence）の列で、各要素は構文の種類を表す `path` と、ファイルと行を持つ `location` を持つ。

```julia
using AspectWeaver

code = Meta.parseall("""
load_item(1)
save_item(2)
"""; filename = "orders.jl")
result = select_joinpoints(code, PC(:call_function; pattern = "item"))
@assert [(o.location.line, o.path) for o in result.occurrences] == [
    (1, "/call[@name='load_item'][@argc='1']"),
    (2, "/call[@name='save_item'][@argc='1']")]
```

- 織込みと同時に件数を確かめるには、`weave` に `diagnostics` を渡して `selected_count` と `applied_count` を読む（[変換結果の診断](diagnostics.md)）。
- 選ばれる理由と選ばれない理由は `explain_selection`、織込みの前後の比較は `preview_weave` で調べる（[選択と生成コードの調査](debugging.md)）。
- 選びたい式に印を付けて、Pointcutの候補を作らせることもできる（[印を付けた式からPointcut候補を得る](suggestions.md#印を付けた式からPointcut候補を得る)）。

## `Pointcut` factory

`Pointcut(kind; ...)` は、定義済みのPointcutを関数呼出しから作るfactoryである。`PC` は同じfactoryを指す公開aliasで、専用マクロと同じく `Aspect` に渡せる。名前を照合するkindでは、`pattern` を省略すると名前の制約を外す。構文だけで選択するkind（無名関数の構文、for、generator）は `pattern` を取らず、その構文に属するjoinpointを選ぶ。

```julia
using AspectWeaver

pc = PC(:call_function; pattern=:target, argc=1)
code = quote
    hits = Int[]
    target(x) = x + 1
    result = target(4)
    @assert result == 5
    copy(hits)
end
advice = @AdviceBefore(jp -> :(() -> push!(hits, 1)))
output = weave(code, [Aspect(pc, advice)])
@assert Core.eval(Module(gensym(:FactoryExample)), output) == [1]
```

次の22種類を `kind` に指定できる。表の `pattern` はすべて省略可能で、名前の制約以外の既定値は変わらない。`file` は任意の `String`、`line` は0以上の `Int` として全種類に指定でき、省略時は `""` と `0` になる。専用マクロは呼出し元のsource位置を記録する。

| `kind` | keywordと既定値 | 作られるPointcut |
| :--- | :--- | :--- |
| `:assignment` | `pattern`; `type=nothing` | 変数代入。`type` は左辺に明記された型注釈の構文を照合する |
| `:assignment_array` | `pattern` | 配列要素への代入 |
| `:assignment_struct` | `pattern` | fieldへの代入 |
| `:call_function` | `pattern`; `argc=nothing` | 関数呼出し。`argc` は非負整数 |
| `:execution_function` | `pattern`; `args=nothing` | 名前付き関数の本体 |
| `:execution_do_block` | `args=nothing` | do callbackの本体 |
| `:execution_arrow` | `args=nothing` | arrow関数の本体 |
| `:execution_anonymous_function` | `args=nothing` | `function (...) ... end` の無名関数本体 |
| `:module` | `pattern`; `notbare=true` | 通常module。`false` ならbaremodule |
| `:struct` | `pattern`; `mutable=false` | struct宣言。`mutable` は宣言の種類を指定 |
| `:reference` | `pattern` | 参照式から作られたref node。基底変数名で照合 |
| `:reference_array` | `pattern`; `index_count=nothing` | 添字参照。`index_count=0` なら添字のない読出し `r[]` だけを選ぶ |
| `:reference_struct` | `pattern` | field参照 |
| `:update_assignment` | `pattern`; `op=nothing` | 更新代入。`op` は `:+`、`:-`、`:*`、`:/`、`Symbol("//")`、`Symbol("\\")`、`:^`、`:÷`、`:%`、`:|`、`:&`、`:⊻`、`:<<`、`:>>`、`:>>>` のいずれか |
| `:for` | `iterc=nothing` | 通常のfor。`iterc` は正の整数で、range節の個数を表す |
| `:generator` | `iterc=nothing` | generator式またはcomprehension。`iterc` は正の整数で、range節の個数を表す |
| `:macro_call` | `pattern` | macroの呼出し。名前は `@` を含めて書く（`Symbol("@trace")`）。専用マクロはない（[macroの呼出しと定義の選択](#macroの呼出しと定義の選択)） |
| `:macro_definition` | `pattern` | macro定義。名前は `@` を含めずに書く（`:trace`）。専用マクロはない |
| `:short_circuit` | `op=nothing` | ドットのない短絡評価 `x && y`／`x \|\| y` の式全体。`op` は `Symbol("&&")`、`Symbol("\|\|")`、または両方を選ぶ `nothing`。専用マクロはない（[短絡評価と連鎖比較の選択](#短絡評価と連鎖比較の選択)） |
| `:chained_comparison` | なし | ドットのない連鎖比較 `a < b <= c` の式全体。専用マクロはない |
| `:default_argument` | `owner=nothing`、`parameter=nothing`、`keyword=nothing`、`position=nothing` | 名前付き関数の定義にある引数の既定値の評価。`owner` は関数の名前、`parameter` は引数の名前、`keyword` はkeyword引数なら `true`・位置引数なら `false`、`position` は宣言の位置。専用マクロはない（[引数の既定値の選択](#引数の既定値の選択)） |
| `:xpath` | `xpath` | XPathの文字列で選ぶPointcut。`@PointcutXPath` と同じ選択で、`xpath` は省略できない |

`:call_function` の名前は、呼出し先の構文から取る（`Module.f(x)` や `Ref{Int}(x)` の名前は[WithArgsを使う呼出しAdvice](calls.md)を参照）。呼出し先が `GlobalRef` のcall（マクロの展開や生成したコードが埋め込む `GlobalRef(Base, :sin)` などの呼出し）には名前を付けない。このため、`pattern` を指定したPointcutはこのcallを選ばない。`pattern` を省略した `PC(:call_function)` とXPathの `//call` は選ぶ。

`Ref` や0次元配列への `r[] = value` のように添字のない代入は、`r[] += value` と同じく `:assignment_array` で選ばれ、WithArgsは添字を空の列として渡す。添字のない読出し `r[]` は、`PC(:reference_array; pattern = :r, index_count = 0)` のように `index_count = 0` を指定したときだけ選ばれる。`index_count` を指定しない `:reference`、`:reference_array`、`:reference_struct` は、これまでどおり `r[]` を選ばない。`index_count` に指定できるのは `0` と既定の `nothing` だけで、ほかの値は `ArgumentError` になる。専用マクロには対応する引数がない。

Juliaは型付きの空配列 `T[]` を `r[]` と同じ構文で表し、どちらも `getindex(T)` にloweringする。このため `pattern` を省略すると、`Int[]` も名前 `Int` の読出しとして選ばれる。織り込んだコードも同じ `getindex` を呼ぶので、値は変わらない。型付きの空配列を除くには、`pattern` で名前を指定する。`Vector{Int}[]` のように基底が `T{...}` の式は、`T{...}[i]` と同じく参照として扱わない。`f()[]` のように基底が名前でない読出しは、`name` 属性のない読出しとして選ばれる。`r[1][]` や `r.x[]` の最外の `[]` は、`ref` 属性が `%[]` でないため選ばれない。Aroundは、添字のある参照と同じく使えない。

添字のない読出しは、それを選ぶPointcutを含むweaveやinspectionで作ったindexにだけ、XML要素 `zeroref` として現れる。`ref` 要素ではないので、`//ref` や既存のPointcutの選択は変わらない。このindexでも、ほかのoccurrenceのidは変わらず、`zeroref` のidはその後に続く。同じindexを使う `//*` のようなXPathは `zeroref` も選ぶ。`InspectionContext` を使う `select_joinpoints`、`explain_selection`、`preview_weave` は、このPointcutを渡したときだけ別のindexを作る。`explain_selection` は、参照の照合の結果に `index_count` の検査を加える。

### 短絡評価と連鎖比較の選択

ドットのない短絡評価 `x && y`／`x || y` の式全体は `PC(:short_circuit)` で、ドットのない連鎖比較 `a < b <= c` の式全体は `PC(:chained_comparison)` で選ぶ。`PC(:short_circuit; op = Symbol("&&"))` は `&&` だけを、`op = Symbol("||")` は `||` だけを選ぶ。連鎖比較はJuliaの構文の `Expr(:comparison, ...)` で、`a < b` のような1つの比較は通常のcallとして `PC(:call_function; pattern = :<)` で選ぶ。ドット付きの `x .&& y` と `a .< b .< c` は、これまでどおりbroadcastのcallとして選び（[broadcastの選択とAdvice](#broadcastの選択とAdvice)）、この2種類では選ばない。

```julia
using AspectWeaver
code = quote
    events = Any[]
    rhs() = (push!(events, :rhs); 7)
    function early(flag)
        flag && return :early
        :late
    end
    (false && rhs(), true && rhs(), early(true), early(false), 1 < 2 <= 3)
end
returned = @AdviceAfterReturning(jp -> :(value -> push!(events, (:returned, value))))
output = weave(code, [Aspect(PC(:short_circuit; op = Symbol("&&")), returned)])
result = Core.eval(Module(gensym(:ShortCircuitExample)), output)
@assert result == (false, 7, :early, :late, true)
```

Adviceは式全体の評価に付き、被演算子を先に評価しない。`false && error("rhs")` の右辺は実行されず、`true && 7` の値は `7` のままで、AfterReturningも `7` を受け取る。値を `Bool` に変換しない。`1 && rhs()` のように左辺が `Bool` でなければ、Juliaと同じく右辺を評価する前に `TypeError` を送出し、AfterThrowingがそれを受け取る。連鎖比較は元の `Expr(:comparison, ...)` のまま残し、loweringをJuliaに任せる。このため `lo() < mid() <= hi()` の `mid()` は1回だけ評価される。被演算子の評価順はJuliaのloweringに従い、AspectWeaverは保証しない。被演算子にある `flag && return :early` の `return` は、新しいclosureに移さないので、囲む関数から返る。このときAfterReturningは実行されず、Afterは実行される。被演算子の中の関数呼出しなどは、これまでどおり個別に選べる。

適用できるのは、引数の情報を受け取らないBefore・AfterReturning・AfterThrowing・Afterだけである。WithArgs、実行時のAround、AppendFront・AppendBack・Rewriteは、Aspectを作るときに `ArgumentError` になる。XPathで選んだ場合も、weaveのときに未対応として扱う。実行時に判定する条件（`RuntimeIf` など）も使えない。

この2種類の式は、それを選ぶPointcutを含むweave・inspection・previewで作ったindexにだけ、XML要素 `shortcircuit`（`op` 属性に `&&` または `||`）と `comparison` として現れる。添字のない読出しの `zeroref` と同じく、ほかのoccurrenceのidは変わらず、新しい要素のidはその後に続く。この2種類を含まない選択のindexとXMLは変わらないので、既存のXPathの選択も変わらない。この2種類と同じweaveにあるXPathは、新しい要素を含むindexで評価する。被演算子の要素はこの要素の子になるので、`//function/call` のような親子の軸を使うXPathの選択が変わることがある。XPathだけで `//shortcircuit` を書いても、このindexは作られない。`explain_selection` は、種類の検査（`operation`）と、`op` を指定した場合の `op` の検査を加える。

### 引数の既定値の選択

`PC(:default_argument)` は、名前付き関数の定義（`function f(...) ... end` と短縮形 `f(...) = ...`）にある引数の既定値の評価を選ぶ。joinpointは既定値の右辺の式で、Adviceは呼出しがその引数を渡さず、Juliaが既定値を評価するときだけ実行する。引数の最終的な値からは、既定値を評価したかどうかは分からない。`f(x = 1)` の `f()` と `f(1)` は同じ値になるが、Adviceは `f()` でだけ実行する。

```julia
using AspectWeaver
code = quote
    events = Any[]
    seed30() = (push!(events, :seed); 2)
    weight30(x) = (push!(events, (:weight, x)); 10x)
    function build30(x = seed30(); weight = weight30(x))
        x + weight
    end
    values = (build30(), build30(5), build30(5; weight = 7), build30(; weight = 7))
    (values, events)
end
before(label) = @AdviceBefore(jp -> :(() -> push!(events, $(QuoteNode(label)))))
aspects = [
    Aspect(PC(:default_argument; owner = :build30, parameter = :x), before(:x)),
    Aspect(PC(:default_argument; owner = :build30, parameter = :weight), before(:weight))
]
output = weave(code, aspects)
values, events = Core.eval(Module(gensym(:DefaultArgumentExample)), output)
@assert values == (22, 55, 12, 9)
@assert events == [:x, :seed, :weight, (:weight, 2), :weight, (:weight, 5), :x, :seed]
```

`build30()` は両方の既定値を、`build30(5)` は `weight` だけを、`build30(; weight = 7)` は `x` だけを評価し、`build30(5; weight = 7)` はどちらも評価しない。

keywordで選ぶ範囲を絞る。`owner` は定義に書いた関数の名前（`Base.show` のように修飾した名前は `"Base.show"`）、`parameter` は宣言した引数の名前で、どちらもSymbolなら完全一致、Stringなら部分一致、`nothing` なら制約なしになる。`keyword` はkeyword引数を `true`、位置引数を `false` で選び、`nothing` なら両方を選ぶ。`position` は、位置引数の宣言の中、またはkeyword引数の宣言の中で、書いた順に数えた1から始まる位置である。`f(a, b = 1; c = 2)` の `b` は `keyword = false, position = 2`、`c` は `keyword = true, position = 1` になる。`@nospecialize(x = 1)` と `@nospecialize(x) = 1` の既定値も選び、`where` や戻り値型注釈があっても同じである。無名関数、arrow、doブロック、`@generated` の定義の既定値は選ばない。

既定値の右辺は元の位置に残し、`begin callback(); 元の右辺 end` に置き換える。既定値の式を本体や別のclosureへ移さないので、評価の時点、評価の順、束縛はnativeと同じになる。既定値は先行の引数を参照でき、後続の引数と同じ名前は外側の変数を指す。keyword引数の既定値は、渡されなかったものだけを左から右へ評価する。既定値が例外を送出すると、後続の既定値と本体は実行しない。省略できる位置引数からJuliaが作る補完のmethodと、そのdispatchも変わらない。同じ関数のexecutionのAdviceは、既定値の評価の後に実行する。既定値の中の関数呼出しは、このkindを使っても `PC(:call_function)` などでは選ばない。

適用できるのは、引数の情報を受け取らないBeforeだけである。joinpointは `JoinPointDefault` で、`original_full_expr` は既定値の右辺になる（値や名前だけの右辺はblockで包む）。After・AfterReturning・AfterThrowing、WithArgs、実行時のAround、AppendFront・AppendBack・Rewriteは、既定値の中の `return`・代入・例外の扱いが要るので、Aspectを作るときに `ArgumentError` になる。XPathで選んだ場合も、weaveのときに未対応として扱う。実行時に判定する条件（`RuntimeIf` など）も使えない。

既定値は、このkindを含むweave・inspection・previewで作ったindexにだけ、関数の `function` 要素の子のXML要素 `defaultarg`（`owner`・`name`・`keyword`・`position` 属性）として現れる。短絡評価の `shortcircuit` と同じく、ほかのoccurrenceのidは変わらず、新しい要素のidはその後に続く。このkindを含まない選択のindexとXMLは変わらない。`Within(PC(:execution_function; pattern = :f))` は、関数 `f` の既定値も選ぶ。

許可されていないkeyword、種類に適用できないkeyword、不正な値、未知のkindは `ArgumentError` になる。`args` は既存の引数条件または引数条件を返す関数の反復可能値を受け取る。引数条件の形式は[関数の引数条件](signatures.md)を参照。

`PC(:call_function)` は名前のない呼出しも含む。`PC(:execution_function)` は名前付き関数だけを選び、無名関数は上表の専用kindで選ぶ。この省略時の動作と異なり、空のString（`pattern=""`）は名前のない位置にも一致するため、無名関数も選ぶ。`pattern=NamePrefix("")` は名前のある位置だけに一致するため、名前付き関数だけを選ぶ。無名関数だけを選ぶには `:execution_arrow`、`:execution_do_block`、`:execution_anonymous_function` を使う。Adviceを適用できる構文は[対応範囲](#対応範囲)を参照。

Pointcutマクロは、次の表に挙げた三つの名前のどれで書いても同じ動作をする。

| canonical名 | prefix-only名 | prefix-plus-term名 |
| :--- | :--- | :--- |
| `@PointcutAssignment` | `@PCAssignment` | `@PCAssign` |
| `@PointcutAssignmentArray` | `@PCAssignmentArray` | `@PCAssignArr` |
| `@PointcutAssignmentStruct` | `@PCAssignmentStruct` | `@PCAssignStruct` |
| `@PointcutCallFunction` | `@PCCallFunction` | `@PCCallFunc` |
| `@PointcutExecutionFunction` | `@PCExecutionFunction` | `@PCExecFunc` |
| `@PointcutExecutionDoBlock` | `@PCExecutionDoBlock` | `@PCExecDoBlock` |
| `@PointcutExecutionArrow` | `@PCExecutionArrow` | `@PCExecArrow` |
| `@PointcutExecutionAnonymousFunction` | `@PCExecutionAnonymousFunction` | `@PCExecAnonFunc` |
| `@PointcutModule` | `@PCModule` | — |
| `@PointcutStruct` | `@PCStruct` | — |
| `@PointcutReference` | `@PCReference` | `@PCRef` |
| `@PointcutReferenceArray` | `@PCReferenceArray` | `@PCRefArr` |
| `@PointcutReferenceStruct` | `@PCReferenceStruct` | `@PCRefStruct` |
| `@PointcutUpdateAssignment` | `@PCUpdateAssignment` | `@PCUpdateAssign` |
| `@PointcutFor` | `@PCFor` | — |
| `@PointcutGenerator` | `@PCGenerator` | — |
| `@PointcutXPath` | `@PCXPath` | — |

Adviceマクロにも、上表と同じ形の短縮名（`@AdviceAfterReturningWithArgs` に対する `@ADAfterReturningWithArgs` と `@ADAfterReturnArgs` など）がある。

関数呼出しを選ぶには、`PC(:call_function; pattern = :f)` または `@PCCallFunc(:f)` を使う。

参照Pointcutの `pattern` はfield名ではなく、参照式の基底変数名を照合する。単独の `a` は参照nodeにならず、`a[i]` は `a` の参照として、`obj.field` は `obj` の参照として扱う。選択されるのはAST解析が作った各参照occurrenceなので、入れ子の式では複数の参照が選ばれることがある。`a[i][j]` の最外参照は `:reference_array` の対象外、`a[i].field` のように添字を先に持つ参照は `:reference_struct` の対象外となる。最後の操作で選ぶには `ReferenceKind`（[参照の最後の操作で絞る](#参照の最後の操作で絞る)）を組み合わせる。

更新代入の `op` は `+=` などの代入演算子を外した演算子を `Symbol` で指定する。通常の `@PointcutAssignment` と更新代入は別の条件ではなく、広い代入selectorが更新代入も選ぶ。`iterc` はソースに書かれたrange節の個数であり、実行時の反復回数ではない。generator selectorは遅延generatorも選択する。

`[i + j for i = 1:2 for j = 1:i]` のように `for` を重ねたgeneratorでは、外側、中段、最も内側のgeneratorのそれぞれにAdviceを付けられる。外側のgeneratorへのAdviceは作った時点で1回、内側へのAdviceは外側の反復ごとに動く。Juliaのloweringが `Base.Flatten` と `collect` を使う版（1.10・1.11・1.12・1.13で確かめた）では、織り込んだコードもそれらを呼ぶ。この判定は、load時に動いているJuliaの `Meta.lower` の結果から行う。loweringが違う版では、外側と中段のgeneratorへのAdviceを、`strict=false` でも `ArgumentError` で拒否する。その場合も、最も内側のgeneratorとその内側の式は選べる。

`T[f(i) for i in xs]` のような型付きの内包表記で、`T[...]` の直接の引数のgeneratorにAdviceを付けると、織り込んだコードは `collect(T, gen)` で配列を作る。filterのない形では、Juliaの専用の経路と同じく、反復の式を型の式より先に評価する。filterのある形では、Juliaのloweringと同じく型の式を先に評価する。Adviceを持たないAspectは、このgeneratorを変えずに残す。この順は、load時に動いているJuliaの `Meta.lower` の結果から決める（1.10・1.11・1.12・1.13で確かめた）。順が違う版では、このgeneratorへのAdviceを `strict=false` でも `ArgumentError` で拒否する。その場合も、generatorの内側の式は選べる。Adviceを付けた内包表記はJuliaの専用の経路を使わないため、初回の呼出しのコンパイルが重くなる（1.13.1で約4倍）。2回目以降の呼出しには影響しない。

名前をSymbolで渡すと完全一致、Stringで渡すと部分一致で照合する。たとえば `@PointcutCallFunction(:f)` は `f`、`@PointcutCallFunction("foo")` は `foobar` に一致する。

`@PointcutCallFunction(:f, 2)` の第2引数は位置引数の個数を指定する。キーワード引数は数えない。位置引数に `xs...` がある場合、展開後の個数は静的に分からないため、個数を指定したPointcutには一致しない。個数を省略すれば照合対象になる。

`@PointcutAssignment(:x, Int)` は、`x::Int = rhs` のように左辺に `Int` と書いた代入を選ぶ。マクロの第2引数は式を評価せず、型注釈の構文として保存する。`@PointcutAssignment(:x, Vector{Int})` のような型式も指定でき、明示的に引用した `:Int` や `:(Vector{Int})` も使える。省略または `nothing` は型注釈の制約なしを意味する。

factoryでは `PC(:assignment; pattern=:x, type=:Int)` のように `Symbol` または `Expr` を渡す。`type=Int` のような型の値は受け取らない。照合では名前の解決、型推論、下位型の判定を行わず、`x = 1` も `Int` の条件には一致しない。

次の例は `x::Int = 1` だけを選び、後の `x = 2` ではAdviceを実行しない。

```julia
using AspectWeaver

pc = @PointcutAssignment(:x, Int)
code = quote
    hits = Int[]
    function annotated()
        x::Int = 1
        x = 2
        x
    end
    @assert annotated() == 2
    copy(hits)
end
before = @AdviceBefore(jp -> :(() -> push!(hits, 1)))
diagnostics = WeaveDiagnostic[]
output = weave(code, [Aspect(pc, before)]; diagnostics)
@assert only(diagnostics).selected_count == 1
@assert Core.eval(Module(gensym(:AnnotationExample)), output) == [1]
```

`@PointcutModule(:M, notbare)` と `@PointcutStruct(:S, mutable)` の第2引数は、上表の `notbare` と `mutable` と同じ意味で、指定した種類だけに一致する。

## macroの呼出しと定義の選択

`PC(:macro_call; pattern=Symbol("@trace"))` はmacroの呼出しを選び、`PC(:macro_definition; pattern=:trace)` はmacro定義を選ぶ。選ぶ要素はXPathの `//macrocall[@name='@trace']` と `//macro[@name='trace']` と同じで、`Within` と組み合わせるとmacroの引数の中にある呼出しを選べる。

```julia
using AspectWeaver

scope = Module(gensym(:MacroExample))
Core.eval(scope, :(macro trace(ex)
    esc(ex)
end))
code = quote
    hits = Symbol[]
    load(x) = x + 1
    @trace load(1)
    load(2)
    copy(hits)
end
traced = PC(:call_function; pattern=:load) & Within(PC(:macro_call; pattern=Symbol("@trace")))
advice = @AdviceBefore(jp -> :(() -> push!(hits, :traced)))
@assert Core.eval(scope, weave(code, [Aspect(traced, advice)])) == [:traced]
@assert parse_pointcut(repr(traced)) == traced

definitions = select_joinpoints(:(macro trace(ex)
    esc(ex)
end), PC(:macro_definition; pattern=:trace))
@assert length(definitions.occurrences) == 1
```

名前は、XMLの `name` 属性と同じく、ASTに書かれたmacroの名前の文字列で照合する。呼出しの名前は `@` を含み、定義の名前は `@` を含まない。`macro trace(ex) ... end` の定義は `:trace` で、その呼出し `@trace x` は `Symbol("@trace")` で選ぶ。`Symbol` は名前全体の一致、`String` は部分一致である。

修飾した呼出しの名前から修飾は外さない。`Helpers.@trace x` の名前はJuliaの表示どおり `Helpers.var"@trace"` で、`Symbol("@trace")` には一致しない。修飾した呼出しだけを選ぶには `Symbol("Helpers.var\"@trace\"")`、修飾の有無を問わず選ぶには `"@trace"` を指定する。

選ぶのは、前処理の後に残っているmacroの構文である。`AspConfig(expand_dot_macro=true)` で展開した `@.` は残らないため、`PC(:macro_call; pattern=Symbol("@__dot__"))` に一致しない。`@trace(xs) do x ... end` のようにdoブロックを渡した呼出しは、doブロックを含む1つのmacroの呼出しとして選ぶ。macroが展開後に作るコードは選ばない。

2つのkindは、weaveの時も常にXMLの経路で選ぶ。適用できるAdviceの判定は、同じXPathで選んだ場合と同じである。たとえばmacroの呼出しにはBeforeとAfterを適用でき、AroundとWithArgsは `ArgumentError` になる。

## 元構文による無名関数の選択

三つの専用マクロで、無名関数の元構文ごとに本体を選べる。名前条件は取らず、省略可能な第1引数に静的な引数条件を渡す。省略または `nothing` は引数の制約なし、`[]` は引数宣言数ゼロを意味する。条件の詳細は[関数の引数条件](signatures.md)を参照。

| 公開マクロ | 選択する本体 |
| :--- | :--- |
| `@PointcutExecutionDoBlock(args=nothing)` | doブロックのcallback |
| `@PointcutExecutionArrow(args=nothing)` | `->` で定義した関数 |
| `@PointcutExecutionAnonymousFunction(args=nothing)` | `function (...) ... end` で定義した無名関数だけ |

これらは名前付き関数を選択しない。`@PointcutExecutionAnonymousFunction` はarrowとdoブロックも選択しない。XMLの `function` 要素の `syntax` 属性を使う次のXPathも利用できる。

| XPath | 選択する本体 |
| :--- | :--- |
| `//function[@syntax='do']` | doブロックのcallback |
| `//function[@syntax='arrow']` | `->` で定義した関数 |
| `//function[@syntax='anonymous-function']` | `function (...) ... end` で定義した無名関数 |
| `//function[@syntax='arrow' or @syntax='anonymous-function']` | 上のarrowと無名のfunctionの両方 |

名前付き関数には `syntax` 属性を付けない。`//function[not(@name)]` は3構文をすべて選択する。doブロック内のarrowや、呼出しの引数として渡したarrowの属性は `arrow` のままとなる。入れ子のdoブロックはそれぞれ `do` として選択する。`syntax` 属性はXMLで照合できるが、`to_path` と `listepath` の表示文字列には含めない。

次の例は同じコードを三つの専用マクロと二つのXPathで変換し、選択された関数の呼出しだけにAdviceを実行する。

```julia
using AspectWeaver
code = quote
    seen = Int[]
    arrow = x -> x + 1
    anonymous = function (x)
        x * 2
    end
    named(x) = x + 10
    a = arrow(2)
    b = anonymous(3)
    c = map([4]) do x
        x - 1
    end
    @assert (a, b, c, named(1)) == (3, 6, [3], 11)
    copy(seen)
end
for (pointcut, expected) in (
    (@PointcutExecutionDoBlock([AAny(:x)]), [4]),
    (@PointcutExecutionArrow(), [2]),
    (@PointcutExecutionAnonymousFunction(nothing), [3]),
    (@PointcutXPath("//function[@syntax='arrow' or @syntax='anonymous-function']"), [2, 3]),
    (@PointcutXPath("//function[not(@name)]"), [2, 3, 4]),
)
    before = @AdviceBeforeWithArgs(:typed, jp -> :(info -> push!(seen, info.args[1])))
    output = weave(code, [Aspect(pointcut, before)])
    @assert Core.eval(Module(gensym(:SyntaxExample)), output) == expected
end
```

## broadcastの選択とAdvice

`@PCCallFunc(:f)` は `f.(xs)`、`@PCCallFunc(:+)` は `xs .+ ys` を選ぶ。ドット付き演算子はドットを外した名前で照合する。`dest .= rhs` は代入、`dest .+= rhs` は `op=:+` の更新代入として選ぶ。これらのcall／assign要素は、XMLの `parallel` 属性が `true` になる。

関数の返値などを左辺に使い、基底の変数名がない `.=`／`.+=` はXMLの `name` 属性を持たない。`PC(:assignment)`、`PC(:update_assignment)` のように名前の条件を省略するか、対応するXPathで選ぶ。名前を指定したPointcutは、その位置には一致しない。

引数情報を受け取らないBefore／AfterReturningなどのAdviceは、broadcast式全体の最外側に適用する。Beforeのcallbackは要素ごとではなく、その式の実行ごとに一度呼ぶ。空の配列でも式のBeforeは一度実行する。`f.(g.(xs))` なら `f`、`dest .= f.(xs)` なら代入全体を選ぶ。

```julia
using AspectWeaver

code = quote
    hits = Int[]
    f(x) = x + 1
    g(x) = x * 2
    result = f.(g.([1, 2]))
    @assert result == [3, 5]
    copy(hits)
end
before = @AdviceBefore(jp -> :(() -> push!(hits, 1)))
output = weave(code, [Aspect(@PCCallFunc(:f), before)])
@assert Core.eval(Module(gensym(:BroadcastCallExample)), output) == [1]
```

融合途中の `g.(xs)` や代入右辺の `f.(xs)` はXMLで調べられるが、そこにAdviceを織り込むと中間結果の評価が増えてJuliaの融合を変えるため、適用時に理由付きの `ArgumentError` になる。通常の呼出し、block、キーワード引数、splat、タプルの生成、calleeの計算式などでJuliaが融合を区切る場合は、その内側のbroadcastを別に選べる。

元のドット構文を保持するため、添字・callee・右辺の評価、viewへの書込み、BroadcastStyleはJuliaの規則に従う。次の更新代入の例でも、`dest` は元の配列と同じオブジェクトを参照する。

```julia
using AspectWeaver

code = quote
    hits = Int[]
    dest = [1, 2]
    original = dest
    dest .+= 3
    @assert dest === original
    @assert dest == [4, 5]
    copy(hits)
end
before = @AdviceBefore(jp -> :(() -> push!(hits, 1)))
output = weave(code, [Aspect(@PCUpdateAssign(:dest, :+), before)])
@assert Core.eval(Module(gensym(:BroadcastUpdateExample)), output) == [1]
```

WithArgsとAroundはbroadcastでは使えない。既定のstrictモードでは理由付きの `ArgumentError` とし、`strict=false` では未対応の診断を残して、その位置への適用を省く。融合途中の式と、展開していない `@.` の引数内への適用は、`strict=false` でも拒否する。`@.` の内部を選ぶ場合は、`f.(xs)` や `.=` のようにドット構文を明示するか、後述の `expand_dot_macro` を使う。

ドット付き短絡評価 `x .&& y`／`x .|| y` と、ドット付きの比較を含む連鎖比較 `a .< b .< c` は、Juliaが式全体を1つのbroadcastに融合する。そのため式全体を1つのcall要素として選び、`parallel` 属性は `true` になる。名前は `&&`、`||`、または連鎖比較のすべての演算子に共通するドットなしの演算子（`a .< b .< c` なら `<`）で、演算子が混在する連鎖比較には名前がない。`argc` はオペランドの数を表す。適用できるのは引数情報を受け取らないAdviceだけで、融合するオペランドへの適用は拒否する。ドットのない短絡評価と連鎖比較は、[短絡評価と連鎖比較の選択](#短絡評価と連鎖比較の選択)の `:short_circuit` と `:chained_comparison` で選ぶ。

`x |> f` と同じく、`xs .|> f` は `|>` と右辺の `f` の2つのcallになる。右辺の `f` は引数1個のbroadcast呼出しとして選び、`parallel` 属性は `true` になる（`Broadcasting()` に一致する）。`f` は要素ごとに呼ばれるが、Before／AfterReturningなどのAdviceは要素ごとではなく `xs .|> f` 全体の実行ごとに一度働く。WithArgsとAroundは他のbroadcastと同じく使えない。

`AspConfig(expand_dot_macro=true)` を指定すると、索引を作る前にBaseの `@.` を `Base.Broadcast.__dot__` の展開結果へ置き換える。展開後のドット構文は明示したドット構文と同じく選べる。このとき `//macrocall[@name='@__dot__']` のように `@.` 自体を選ぶXPathは、そのmacro呼出しを選ばなくなる。修飾のない `@.` はBaseのmacroとみなし、`Base` 以外で修飾した `@.` は展開しない。既定は `false` で、動作は変わらない。他のmacroの引数の中にある `@.` も展開するので、引数の構文を見るmacroには展開後の式が渡る。

## 条件を組み合わせる

`PC` で選ぶ構文を決め、`&` で名前、タグ、ソース上の範囲を絞る。次の例は、`App.Storage` 内に書かれた呼出しのうち、名前が `load_` で始まり、`tracked` タグが付いた位置を選ぶ。

```julia
using AspectWeaver

calls = PC(:call_function)
storage = PC(:module) & ModulePath((:App, :Storage))
pc = calls & NamePrefix("load_") & Tagged(:tracked) & Within(storage)

code = quote
    module App
        module Storage
            load_item(x) = x
            @attr tracked load_item(1)
            load_item(2)
        end
    end
end
diagnostics = WeaveDiagnostic[]
output = weave(code, [Aspect(pc, @AdviceNothing())]; diagnostics)
@assert only(diagnostics).selected_count == 1
```

`Pointcut` は選択対象、`PointcutCondition` はその対象を絞る条件を表す。条件は単独で `Aspect` に渡さず、Pointcutへ追加する。条件を追加しても元のPointcutは変わらない。

| 条件 | 選択する範囲 |
| :--- | :--- |
| `NamePrefix("load_")` | XMLの `name` 属性が `load_` で始まる位置 |
| `Tagged(:tracked)` | XMLの `attr` 属性に、空白で区切られた完全一致の `tracked` タグがある位置 |
| `ModulePath((:App, :Storage))` | 与えたASTの根から選択したmodule自身までのmodule名が、この順序で完全一致する位置。moduleを選ぶPointcut専用 |
| `Broadcasting(true)`／`Broadcasting(false)` | `true` はbroadcastの呼出しと代入（`f.(xs)`、`xs .+ ys`、`x .&& y`、`a .< b .< c`、`dest .= rhs`、`dest .+= rhs`）の位置、`false` はそれ以外の位置 |
| `Within(scope)` | `scope` が選んだ位置自身を除き、ソース上でその内側にある位置 |
| `WithinModule((:App, :Storage))` | `Within(PC(:module) & ModulePath((:App, :Storage)))` と同じ範囲 |
| `InSourceFile(path)` | 記録されたソースのファイルが `path` の位置 |
| `AtSource(path; first_line, last_line)` | 記録されたソースのファイルが `path` で、記録された行が `first_line` 以上 `last_line` 以下の位置 |
| `HasKeyword(:timeout; type=:Real)` | `timeout` という名前のkeyword引数を宣言した関数定義。`type` を指定すれば注釈も比べる。他の引数は問わない |
| `HasWhereUpperBound(:Real; parameter=:T)` | methodの `where` の宣言に、型変数の上限 `Real` を明示した関数定義。`parameter` を指定すれば型変数の名前も比べる |
| `ReferenceKind(:index)`／`ReferenceKind(:field)` | 最後の操作が添字（`a[i][j]`）またはfield（`a[i].field`）の参照の読出し |

名前条件は、既存のXMLの `name` 属性と同じ名前を照合する。たとえば参照の `obj.field` では基底変数の `obj`、修飾した呼出しの `Storage.load_item(1)` では基底名の `Storage` を使う。名前のない計算式による呼出しや参照（`factory()(x)`、`factory().field`）も `PC(:call_function)` や `PC(:reference)` では選ぶが、Symbolの名前と `NamePrefix` では選ばない。

名前の接頭辞だけを指定する場合は、次の省略形も使える。どちらも同じ対象を選ぶ。

```julia
using AspectWeaver
pc = PC(:call_function; pattern=NamePrefix("load_"))
explicit_pc = PC(:call_function) & NamePrefix("load_")
```

### 関数やmoduleの内側を選ぶ

`Within` の範囲は、入れ子の関数やmoduleをまたいでも、通常の構文走査で選べる子孫を含む。

```julia
using AspectWeaver

calls = PC(:call_function)
work = PC(:execution_function; pattern=:work)
pc = calls & Within(work)
```

この `pc` は `work` の本体に書かれた呼出しを選ぶ。`work` の外側で定義された別の関数の本体は、実行時に `work` から呼び出しても、この包含関係に含まれない。

`Within` の範囲は `@PointcutXPath` でも指定でき、XPathは織込み対象と同じ入力XML文書を基準に評価する。

`ModulePath` は、織り込むASTに現れるmodule名を根から順にすべて指定する。上の例で `(:Storage,)` を指定しても `App.Storage` には一致しない。ASTの根を `module Storage ... end` に変えた場合は `(:Storage,)` が一致する。`WithinModule` は既定の `PC(:module)` と同じく通常moduleを選ぶ。baremodule内を選ぶには `Within(PC(:module; notbare=false) & ModulePath((:Storage,)))` のように指定する。

### ソースのファイルと行で絞る

`InSourceFile` と `AtSource` は、織り込む対象のコードが書かれたファイルと行で選ぶ。次の例は `app/orders.jl` の2行目から3行目にある呼出しを選ぶ。

```julia
using AspectWeaver

file = joinpath(pwd(), "app", "orders.jl")
code = Meta.parseall("""
load_order(1)
save_order(2)
load_order(3)
"""; filename = file)
pc = PC(:call_function) & AtSource("app/orders.jl"; base = pwd(), first_line = 2, last_line = 3)
diagnostics = WeaveDiagnostic[]
weave(code, [Aspect(pc, @AdviceNothing())]; diagnostics)
@assert only(diagnostics).selected_count == 2
@assert parse_pointcut(repr(pc)) == pc
```

対象の位置は、ASTに記録された `LineNumberNode` のファイルと行で、occurrenceごとに次の規則で決まる。

1. 引数に `LineNumberNode` を含む式は、その最初の `LineNumberNode` を自分の位置とする。
2. それ以外のoccurrenceは、外側の式の引数のうち、自分より前にある最後の `LineNumberNode` を使う。前にないときは外側の式の位置を使う。外側の式が規則1で位置を決めたときは、その位置が自分より後の行のこともある。
3. どの `LineNumberNode` も当てはまらなければ、ファイルと行は不明になる。

`weave` は、最上位で入れ子になった `:block`・`:toplevel` の文を1列に平らにしてから位置を決める。そのため、最上位の `:block` の中で先頭にある文は、その前にある最上位の `LineNumberNode` を使う。`Meta.parseall` の結果では各文の前に `LineNumberNode` があるので、文の位置はその文を書いた行になる。ただし、`@attr` を付けたblockと、直下に `local` 宣言を持つblockは、1つの文として保つ。

前に `LineNumberNode` のない文は、後の行で選ばれることがある。次の例では、最初の `start_job(0)` の前に行番号がないため、最上位の最初の `LineNumberNode` である2行目を位置とし、`AtSource` は2つの呼出しをどちらも選ぶ。

```julia
using AspectWeaver

file = joinpath(pwd(), "app", "jobs.jl")
code = Expr(:toplevel, :(start_job(0)), LineNumberNode(2, Symbol(file)), :(start_job(1)))
pc = PC(:call_function; pattern=:start_job) & AtSource(file; first_line = 2)
diagnostics = WeaveDiagnostic[]
weave(code, [Aspect(pc, @AdviceNothing())]; diagnostics)
@assert only(diagnostics).selected_count == 2
```

式が複数の行にわたっても、比べるのはこの代表の1行で、式の範囲との重なりは調べない。たとえば関数の定義は `function` の行で比べ、本体の行は含めない。Pointcutの `file`・`line` はPointcutを宣言した場所を表し、この条件とは関係しない。

ファイルの名前は、絶対pathで渡すか、相対pathと絶対pathの `base` で渡す。作業directoryでは解決しない。条件のpathと記録されたファイルは、どちらも `normpath` で正規化した文字列として比べる。シンボリックリンクは解決せず、大文字と小文字も区別する。記録されたファイルがない位置、相対pathの位置（`Meta.parse` の `"none"` など）、`AtSource` で行がない位置には一致しない。

文字列では、正規化した絶対pathと整数の行を保存する（`AtSource("/app/orders.jl"; first_line = 2, last_line = 3)`）。XPathへの変換では、occurrenceの要素の内部属性 `_ajfile`・`_ajline` で比べる。この属性は表示の経路（`listepath` や選択結果の `path`）に現れない。

### keywordの宣言で絞る

`HasKeyword(name)` は、`name` という名前のkeyword引数を宣言した関数定義を選ぶ。他の位置引数とkeyword引数があってもよい。引数の条件（`args`、[関数の引数条件](signatures.md)）は全ての引数の宣言を数と順で照合するが、`HasKeyword` は1つのkeywordの宣言があることだけを求める。

```julia
using AspectWeaver

code = quote
    fetch_page(url; timeout::Real = 10, retries = 3) = url
    send_message(msg; timeout) = msg
    log_message(msg; opts...) = msg
    run_task(f, timeout) = f()
end
selected(pc) = length(select_joinpoints(code, pc).occurrences)
functions = PC(:execution_function)
@assert selected(functions & HasKeyword(:timeout)) == 2
@assert selected(functions & HasKeyword(:timeout; type = :Real)) == 1
@assert selected(functions & HasKeyword(:timeout; hasdefault = false)) == 1
@assert selected(functions & HasKeyword(:opts; variadic = true)) == 1
pc = functions & HasKeyword(:timeout; type = :Real, hasdefault = true)
@assert parse_pointcut(repr(pc)) == pc
```

`run_task` の `timeout` は位置引数なので選ばない。`type` は `KAType` と同じく型注釈の構文で比べ、Symbol、引用した構文（`:(Vector{Int})`）、1つの名前で表せる型（`Real`）を受け付ける。`type = :Real` は `timeout::Real` に一致し、`timeout::Float64`、`timeout::Base.Real`、注釈のない `timeout` には一致しない。部分型の関係は調べない。

`hasdefault` は既定値の有無、`variadic` は可変長のkeyword引数（`opts...`）かどうかを求める。省略するか `nothing` を渡すと、その項目を問わない。`KAAny` などの引数条件は省略時に `false` を求める点が異なる。

関数定義の位置（`execution_function` と無名関数のexecutionのkind）だけに一致し、keywordを渡す呼出し（`f(x; timeout = 1)`）は選ばない。本体の中を選ぶには `PC(:call_function) & Within(functions & HasKeyword(:timeout))` のように `Within` と組み合わせる。文字列では、名前と指定した項目だけを保存する（`HasKeyword(:timeout; type = :Real, hasdefault = true)`）。XPathへの変換では、関数の要素の内部属性 `_ajkeywords` で比べる。この属性はkeywordを宣言した定義だけに付き、表示の経路に現れない。

### 型変数の上限で絞る

`HasWhereUpperBound(bound)` は、methodの `where` の宣言に型変数の上限 `bound` を明示した関数定義を選ぶ。`parameter` を指定すると、その名前の型変数の上限に限る。引数の条件の `AType(:T)` は引数に書いた `::T` を比べ、signatureの外の `where` は見ない。そのため、次の `number28` と `text28` をどちらも選ぶ。`HasWhereUpperBound` は、この `where` の宣言の上限で区別する。

```julia
using AspectWeaver

code = quote
    number28(x::T) where {T <: Real} = x
    text28(x::T) where {T <: AbstractString} = x
    plain28(x::T) where {T} = x
    range28(x::T) where {Int <: T <: Real} = x
    nested28(x::S) where {S <: Vector{T}} where {T <: Real} = x
    container28(x::(Vector{T} where {T <: Real})) = x
end
selected(pc) = length(select_joinpoints(code, pc).occurrences)
functions = PC(:execution_function)
@assert selected(PC(:execution_function; args = [AType(:T)])) == 4
@assert selected(functions & HasWhereUpperBound(:Real)) == 3
@assert selected(functions & HasWhereUpperBound(:AbstractString)) == 1
@assert selected(functions & HasWhereUpperBound(:(Vector{T}); parameter = :S)) == 1
@assert selected(functions & HasWhereUpperBound(:Number)) == 0
pc = functions & HasWhereUpperBound(:Real; parameter = :T)
@assert selected(pc) == 3
@assert parse_pointcut(repr(pc)) == pc
```

`bound` は `AType` と同じく型の構文で比べ、Symbol、引用した構文（`:(Vector{T})`）、1つの名前で表せる型（`Real`）を受け付ける。別名の解決と部分型の判定はしない。`HasWhereUpperBound(:Number)` は `T <: Real` に一致せず、`:(Base.Real)` も `T <: Real` に一致しない。

上限を明示した宣言だけに一致する。`where T`（上限なし）と `where {T >: Int}`（下限だけ）には一致しない。`where {Int <: T <: Real}` は上限の `Real` に一致する。`where {S <: Vector{T}} where {T <: Real}` のように宣言を重ねると、型変数ごとに上限を読み、`S` の `Vector{T}` と `T` の `Real` のどちらにも一致する。引数の型の内側の `where`（`container28` の `x::(Vector{T} where {T <: Real})`）は、method自身の宣言ではないので一致しない。短い形の `f(x)::T where {T <: Real} = x` も一致しない。Juliaはこの `where` を戻り値の型 `T where {T <: Real}` の一部として読むからである。長い形の `function f(x)::T where {T <: Real}` はmethodの宣言として読む。

関数定義の位置（`execution_function` と無名関数のexecutionのkind）だけに一致する。文字列では、上限と指定した `parameter` だけを保存する（`HasWhereUpperBound(:Real; parameter = :T)`）。XPathへの変換では、関数の要素の内部属性 `_ajwherebounds` で比べる。この属性は上限を明示した定義だけに付き、表示の経路に現れない。

### 参照の最後の操作で絞る

`ReferenceKind(kind)` は、参照の読出しを、最後に行う操作（参照の鎖の最も外側の段）で選ぶ。`:index` は添字の読出し（`a[i]`、`a[i][j]`、`obj.field[i]`、`f()[1]`）、`:field` はfieldの読出し（`obj.field`、`a[i].field`、`f().x`）を選ぶ。それより内側の段は問わない。

```julia
using AspectWeaver

code = quote
    a[i][j]
    a[i].field
    obj.field
end
selected(pc) = length(select_joinpoints(code, pc).occurrences)
@assert selected(PC(:reference)) == 5
@assert selected(PC(:reference) & ReferenceKind(:index)) == 3
@assert selected(PC(:reference) & ReferenceKind(:field)) == 2
@assert selected(PC(:reference_array)) == 2
@assert selected(PC(:reference_struct)) == 1
pc = PC(:reference; pattern = :a) & ReferenceKind(:field)
@assert selected(pc) == 1
@assert parse_pointcut(repr(pc)) == pc
```

`a[i][j]` は外側の `a[i][j]` と内側の `a[i]` の2つの参照になり、`a[i].field` も同じく2つになる。`:reference_array` は `@ref` の文字列が `%[]` の参照だけ、`:reference_struct` は文字列が `%.` を含む参照だけを選ぶため、外側の `a[i][j]` はどちらにも一致せず、`obj.field[i]` は `:reference_struct` に一致する。これらのselectorの選択は変わらない。`ReferenceKind` は文字列ではなく最後の段だけを見るので、外側の `a[i][j]` は `:index`、`a[i].field` は `:field` に一致する。`PC(:reference_struct) & ReferenceKind(:index)` のように組み合わせることもできる。

添字のない読出し `r[]` は添字の読出しとして扱い、`index_count = 0` の `:reference_array` と組み合わせたときだけ選ぶ（[`Pointcut` factory](#Pointcut-factory)）。代入（`a[i] = v`、`obj.field = v`）、更新代入、分割代入の対象など、参照の読出し以外の位置には一致しない。文字列では種類だけを保存する（`ReferenceKind(:index)`）。XPathへの変換では、参照の要素の内部属性 `_ajrefkind` で比べる。この属性は表示の経路に現れない。

### 条件の入力と合成の制約

| 入力 | 契約 |
| :--- | :--- |
| `NamePrefix(prefix)` | `String` を渡す。空文字列は名前のある位置すべてに一致する |
| `Tagged(tag)` | 空でなく、空白を含まない `Symbol` を渡す。部分一致では照合しない |
| `ModulePath(path)` / `WithinModule(path)` | 空でないTupleを渡し、各要素は空でないmodule名の `Symbol` とする |
| `Within(scope)` | 通常、条件付き、または合成したPointcutを渡す |
| `InSourceFile(path; base=nothing)` | 空でない `path` を渡す。相対pathには絶対pathの `base` が必要 |
| `AtSource(path; base=nothing, first_line, last_line=first_line)` | `path` と `base` は `InSourceFile` と同じ。行は `Int` で、`1 <= first_line <= last_line` とする |
| `HasKeyword(name; type=nothing, hasdefault=nothing, variadic=nothing)` | `name` は空でない `Symbol`。`type` は `KAType` と同じ型条件、`hasdefault` と `variadic` は `Bool` か `nothing` とする |
| `HasWhereUpperBound(bound; parameter=nothing)` | `bound` は `AType` と同じ型条件で、`nothing` は受け付けない。`parameter` は空でない `Symbol` か `nothing` とする |
| `ReferenceKind(kind)` | `:index` か `:field` を渡す |
| `pointcut & condition` | 通常または合成したPointcutへ条件を追加する |

不正なタグやパス、moduleだけを選ぶと判定できないPointcutへの `ModulePath` はエラーになる。合成では、和集合の両側、または積集合の少なくとも片側がmodule専用なら `ModulePath` を追加できる。module／structなどの制約は[対応範囲](#対応範囲)を参照する。実行時の値・型と呼出し経路による判定は、次節の動的条件で行う。

### 実行時の条件

動的条件は、静的に選んだcall、execution、代入（更新代入を含む）、参照の位置で、Adviceを実行するたびに判定する条件である。`pointcut & 条件` で付ける。

| 条件 | 真になるとき |
| :--- | :--- |
| `CFlow(entry; propagate_tasks=false)` | 現在のTaskで、`entry` が選ぶcall／executionを実行している間。`entry` 自身の実行中も含む |
| `CFlowBelow(entry; propagate_tasks=false)` | `CFlow` と同じだが、`entry` 自身は含まない。再帰では、外側の呼出しは偽、内側の呼出しは真になる |
| `RuntimeArgs(types...; keywords...)` | 引数の値が型に一致する（`isa`）。`:_` は任意の型、末尾の `:...` は残りの位置引数すべてを表す。callではsplatを展開した実引数、executionでは宣言した位置引数ごとの値（可変長はTuple）、代入と更新代入では右辺の値1つと照合する。参照には位置引数がない |
| `RuntimeIf(name)` | `name(info)` が `true` を返す。`info` は型を保つ `(args, kargs)`。代入と参照の `info` は、さらに[参照・代入情報](references.md)の `refs`、代入の `value`、更新代入の `op` を持つ。戻り値が `Bool` でなければ `TypeError` になる |
| `RuntimeTarget(name)` | callのframeが確定した呼び出し先（callee）が `name` の値と `===` である。callとdoのcallだけに付けられる |

```julia
using AspectWeaver
code = quote
    seen = Any[]
    target(x) = x
    entry() = target(1)
    entry()
    target(2)
    target("text")
    copy(seen)
end
mark = @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, info.args[1])))
calls = @PointcutCallFunction(:target)
aspects = [
    Aspect(calls & CFlow(@PointcutExecutionFunction(:entry)), mark),
    Aspect(calls & RuntimeArgs(:String), mark)
]
output = weave(code, aspects; call_scope=:complete)
@assert Core.eval(Module(gensym(:DynamicExample)), output) == [1, "text"]
```

- 判定はAspectの層ごとに、その層へ入るたびに行う。偽なら、その層のAdviceをすべて飛ばして内側へ進む。外側の `proceed` が引数を置き換えた場合は、置換後の値で判定する。引数式は再評価しない。
- 代入と参照に条件を付けると、対象・添字・右辺をAdviceの層より前に、Juliaと同じ順序で1回ずつ評価する。WithArgsのAdviceと同じ準備であり、条件を付けない通常のBeforeとは異なり、Adviceより先に右辺を評価する。添字を含む分割代入では、まだ評価していない添字を `nothing` として条件に渡す。broadcastの代入には条件を付けられない。
- AST置換（`@AdviceRewrite`、AppendFront、AppendBack）にも条件を付けられる。条件は層の入口で1回だけ判定する。`@AdviceRewrite` では `if 条件; 置換後 else 元の式 end` を生成し、AppendFrontとAppendBackでは追加するコードだけを条件で囲む。置換は内側の層と元の式を両方の分岐に複製する。引数と添字は層より前に評価済みのため、複製した部分は評価済みの値を使い、二重には評価しない。ただし、条件付きの置換を同じ位置に重ねると、生成コードは1層ごとにおよそ2倍になる。`weave` と `preview_weave` の `max_output_nodes` で生成コードの大きさの上限を宣言すると、層を組み立てる段階で超えた時点で止め、診断を記録して `ArgumentError` を送出する（[出力の大きさの上限](diagnostics.md#出力の大きさの上限)）。
- 型名と述語名は、名前、`A.B`、`T{...}`、リテラルの型引数に限る構文として保存し、織り込んだコードを評価するmoduleのglobalとして解決する。局所変数は名前を隠さない。関数の値は渡せない。
- `RuntimeIf` の述語には、`RuntimeIf(GlobalRef(provider, :pred))` のように、提供元のmoduleの束縛も渡せる。生成コードにはこの `GlobalRef` が残り、層に入るたびに `provider` の `pred` を通常のJuliaの規則で参照する。そのため、織り込んだコードを評価するmoduleが `provider` の名前を持たなくても判定でき、そのmoduleのglobalや局所変数の同じ名前には隠されない。2つの値は、moduleのobjectが同一（`===`）で名前が同じときだけ `==` になり、同じ名前の別のmoduleを区別する。`RuntimeArgs` と `RuntimeTarget` は `GlobalRef` を受け付けない。この値は `show` で `RuntimeIf(GlobalRef(Main.Provider, :pred))` のように表示できるが、DSLへは書き出せない。moduleのobjectの同一性は文字列に残らず、読み直すと名前の解決の意味が変わるため、strictな書き出しが理由を示す `ArgumentError` になる。Symbolや `A.B` のRuntimeIfは、これまでどおりDSLで往復する。
- `RuntimeArgs` の型引数には、`:(AbstractVector{<:Real})` や `:(Vector{>:Int})` のように境界を書ける。境界の `<:` と `>:` の右側も型の構文に限り、globalとして解決する。たとえば `AbstractVector{<:Real}` は `Int[1, 2]`、`Float64[0.5]`、`Real[1, 2.5]` に一致し、`String["a"]` と `Any[1, 2]` には一致しない。境界は型引数の位置だけで使え、`:(<:Real)` のような最上位の境界と `:(Vector{T <: Real})` は `ArgumentError` になる。
- 型引数の位置には、`:(NamedTuple{(:x, :y)})`、`:(NamedTuple{(:x, :y), Tuple{Int, Int}})`、`:(Val{(1, 2)})` のようにtupleも書ける。tupleの要素は、引用したSymbol、`Int`・`Bool`・`Char`・浮動小数点数のリテラル、型、入れ子のtupleに限る。要素の裸の名前（`:(Val{(N,)})` の `N`）はglobalとして解決し、引用した `:x` は名前の値のまま扱う。照合は `isa` に従い、`NamedTuple{(:x, :y)}` は `(x = 1, y = "a")` に一致し、`(x = 1, z = 2)` と `(y = 2, x = 1)` には一致しない。tupleの中の境界・splat・キーワード・呼び出し、`:((:x, :y))` のような最上位のtupleは `ArgumentError` になる。`Char` と浮動小数点数のリテラルも、tupleの外の型引数（`:(Val{'a'})`）として使える。
- cflowの状態は既定ではTaskごとのカウンターで、`return` や例外の後も `finally` で元に戻る。子Taskには伝わらない。状態は条件の値ごとに持つため、同じ `CFlow` の値を使うAspectは、別々に織り込んだファイルの間でも状態を共有する。DSLから読み直した値は新しい状態を持つ。組込みのPointcutと条件の `==` と `hash` は、型と保存した内容で比べる（マクロで作ったPointcutでは定義位置も含む）。`CFlow`／`CFlowBelow` は入口と `propagate_tasks` で比べ、状態は比べない。そのため、`PC` で作った入口を持つ値と、それをDSLから読み直した値は `==` だが、状態は共有しない。
- `propagate_tasks=true` を指定すると、状態を `Base.ScopedValues` のscoped valueに置く。`Threads.@spawn`、`@async`、`Threads.@threads` などで作った子Taskは、作成した時点の状態を引き継ぐ。親が入口を出た後に子Taskが動いても、作成時に入口を実行中であれば真になる。Julia 1.11以降で使え、Julia 1.10では `ArgumentError` になる。入口に入るたびにscopeを割り当てるため、既定のTaskごとの表より遅い。既に動いているTaskへ状態を渡すには[既存のTaskへ状態を渡す](pointcuts.md#既存のTaskへ状態を渡す)を参照。
- 入口と対象のどちらも、織り込んだコードの中にある必要がある。織り込んでいない呼出しは数えない。
- cflowの判定と入口の加算・減算は、Taskごとの表を引く。頻繁に実行する位置では、その費用を確かめてから使う。
- 動的条件は `Within` の範囲、cflowの入口、`Except` の除外側には置けない。
- `select_joinpoints` とpreviewは静的な候補を返し、実行時に判定する位置のIDを `guarded` に示す。診断の `applied_count` は静的な適用件数で、実行時に抑止した回数は数えない。

#### 既存のTaskへ状態を渡す

`propagate_tasks=true` の状態は、Taskを作成した時点で子Taskへ移る。起動時に作ったworkerのTaskへChannelでjobを送る構成では、jobを送った入口の状態はworkerに移らない。`capture_cflow_context()` は、呼んだ時点の状態を不変の値 `CFlowContext` として保存する。`with_cflow_context(f, context)` は、その状態を当てて `f()` を呼び、その戻り値を返す。

```julia
using AspectWeaver
code = quote
    seen = Any[]
    jobs = Channel{Any}(Inf)
    target(x) = x
    entry(x) = put!(jobs, (capture_cflow_context(), x))
    function drain()
        for (context, x) in jobs
            with_cflow_context(() -> target(x), context)
        end
    end
    worker = schedule(Task(drain))
    entry(1)
    put!(jobs, (capture_cflow_context(), 2))
    close(jobs)
    wait(worker)
    copy(seen)
end
mark = @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, info.args[1])))
# Julia 1.10ではpropagate_tasks=trueを使えず、文脈は状態を運ばない
propagate = isdefined(Base, :ScopedValues)
flow = CFlow(@PointcutExecutionFunction(:entry); propagate_tasks=propagate)
output = weave(code, [Aspect(@PointcutCallFunction(:target) & flow, mark)]; call_scope=:complete)
@assert Core.eval(@__MODULE__, output) == (propagate ? [1] : [])
```

- 対象は `propagate_tasks=true` の `CFlow` と `CFlowBelow` だけである。Taskごとの条件（`propagate_tasks=false`）の状態は保存せず、`with_cflow_context` の中でもworkerのTaskの状態のままになる。
- `capture_cflow_context()` は、呼んだ時点の状態を保存する。後で入口に入ったり出たりしても、保存した文脈は変わらない。状態のidは元の条件と同じなので、同じ条件の値を使うAspectはすべてその文脈で判定する。
- `with_cflow_context` は、cflowのscoped valueだけを `f` の実行の間に置き換え、workerのscope全体は置き換えない。logなど、ほかのlibraryのscoped valueはworkerの値のままである。`f` が正常に終わっても例外を投げても、workerの元の状態に戻る。次に文脈を当てずに実行するjobには、前のjobの状態が残らない。
- `f` の中で入口に入れば、当てた状態に1回分を足す。`f` の中で作った子Taskは当てた文脈を引き継ぐ。同じ文脈を複数のjobや複数のworkerに当てられ、あるworkerの中の入口の出入りは、ほかのworkerと保存した文脈に影響しない。
- 文脈は同じプロセスの中だけで使う。別のプロセスへ送ったり、直列化して読み直したりする用途は対象外である。
- 保存した文脈は、保存した時点で有効な入口のidとその数を持つ不変の配列を参照する。文脈を長く保つと、その配列も解放されない。jobを終えたら文脈を捨てる。
- Julia 1.10では `propagate_tasks=true` の条件を作れないため、`capture_cflow_context()` は空の文脈を返し、`with_cflow_context(f, context)` は `f()` をそのまま呼ぶ。同じコードを1.10でも動かせるが、状態は移らない。

#### 呼び出し先による判定

`RuntimeTarget(name)` は、同じ構文のcallを、実際に呼び出す値で分ける。たとえば高階関数の中の `f(x)` は、静的にはどの呼出しでも同じ候補であり、`RuntimeTarget(:(Base.sin))` を付けると、`f` が `sin` のときだけそのAdviceの層を実行する。

```julia
using AspectWeaver
code = quote
    seen = Any[]
    apply29(f, x) = f(x)
    apply29(sin, 0.5)
    apply29(cos, 0.5)
    copy(seen)
end
mark = @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, info.args[1])))
pc = PC(:call_function; pattern=:f) & RuntimeTarget(:(Base.sin))
output = weave(code, [Aspect(pc, mark)]; call_scope=:complete)
@assert Core.eval(Module(gensym(:TargetExample)), output) == [0.5]
```

- 比較するのは、callのframeが確定した呼び出し先である。呼び出し先を評価し直さない。`f(x)` ではframeが読んだ `f`、`factory()(x)` では1回だけ評価した `factory()` の結果、`handlers[i](x)` では添字を1回評価して取り出した要素と比べる。引数の中で `f` を束縛し直すcallでは、Juliaの評価順で確定した呼び出し先と比べる。
- 外側のAroundの `proceed` が引数を置き換えても、呼び出し先は置き換わらない。`RuntimeArgs` と `RuntimeIf` は置換後の引数で判定し、`RuntimeTarget` は保存済みの呼び出し先で判定する。
- Adviceを持たないAspect（`@AdviceNothing()`）の動的条件は実行しない。
- `name` は名前か `A.B` の構文として保存し、判定するときに、織り込んだコードを評価するmoduleのglobalとして解決する。局所変数は名前を隠さない。関数の値やclosureは渡せず、`ArgumentError` になる。
- 判定は `===` であり、methodのdispatch先は選ばない。`f` が `sin` かどうかは判定できるが、`sin` のどのmethodが呼ばれるかは判定しない。
- 付けられるのは通常のcallとdoのcallである。静的に簡約した条件に `RuntimeTarget` が残るexecution・代入・参照の位置は未対応になり、`strict=true` では `ArgumentError`、`strict=false` では診断の `:unsupported` になる。`PC(:execution_function; pattern=:work) | (calls & RuntimeTarget(:sin))` のように、条件のないexecutionとの合成は使える。broadcastとpipeのcallには、ほかの実行時の条件と同じく付けられない。
- 静的な選択では、ほかの実行時の条件と同じく候補として返し、`guarded` に示す。`explain_selection` では `status` が `"runtime"` になる。

## Pointcut同士を組み合わせる

`a | b` はどちらかが選ぶ位置、`a & b` は両方が選ぶ位置を選ぶ。次の例は `load_item` と `save_item` の呼出しをまとめ、`tracked` タグが付いた位置だけにAdviceを適用する。

```julia
using AspectWeaver

loads = PC(:call_function; pattern=:load_item)
saves = PC(:call_function; pattern=:save_item)
pc = (loads | saves) & Tagged(:tracked)
code = quote
    load_item(x) = x
    save_item(x) = x
    @attr tracked load_item(1)
    @attr tracked save_item(2)
    load_item(3)
end
diagnostics = WeaveDiagnostic[]
output = weave(code, [Aspect(pc, @AdviceNothing())]; diagnostics)
@assert only(diagnostics).selected_count == 2
```

一つの合成Pointcut内で同じjoinpointを複数回選んでも、Adviceの適用は一度となる。選ぶjoinpointの集合は部分の和や積で決まるが、返す順序は単独のPointcutと異なることがある。単独のPointcutは走査でjoinpointを見つけた順、`|`、`&`、`Except` はjoinpointの番号順に返す。両者が異なるのは、1つの式が複数のjoinpointになり、その内側にもjoinpointがある場合だけである。たとえば `f(1) |> g` では、`PC(:call_function)` は `|>`、`f(1)`、`g` の呼出しの順に、`PC(:call_function) | PC(:call_function; pattern=:h)` は `|>`、`g`、`f(1)` の順に返す。詳しくは[和・積・条件の合成](architecture.md#和・積・条件の合成)を参照する。

`&` は `|` より先に結合する。`a | b & c` は `a | (b & c)` と同じで、先に和集合を作る場合は `(a | b) & c` と書く。`a & condition` は引き続き条件の追加を表すため、合成Pointcut全体に条件を付ける場合も括弧で範囲を明示する。

### 差集合

`Except(base, exclude)` は、`base` が選ぶjoinpointのうち `exclude` が選ばないものを選ぶ。比べるのは `&` と同じくjoinpoint自体で、結果は `&` と同じくjoinpointの番号順に並ぶ。次の例は、`log_debug` 以外の呼出しにAdviceを適用する。

```julia
using AspectWeaver

pc = Except(PC(:call_function), PC(:call_function; pattern=:log_debug))
code = quote
    log_debug(x) = x
    work(x) = x
    work(log_debug(1))
    work(2)
end
diagnostics = WeaveDiagnostic[]
output = weave(code, [Aspect(pc, @AdviceNothing())]; diagnostics)
@assert only(diagnostics).selected_count == 2
```

- `exclude` には[実行時の条件](#実行時の条件)を含められず、含めると構築時に `ArgumentError` になる。除外は変換時に決まり、実行時に判定する除外は表せないためである。`base` には実行時の条件を含められ、除外されなかったjoinpointでは `base` の判定がそのまま残る。
- 演算子は用意しない。`|` と `&` は集合の和と積に対応するビット演算子だが、差集合に対応する演算子はなく、`-` や `!` を割り当てると読み違えやすいためである。
- 否定（補集合）は提供しない。全体から除く場合は `Except(PC(:call_function), pc)` のように、除く範囲の全体を `base` に書く。
- `Except` の値は `ExceptPointcut` 型で、`Except` はその別名である。宣言位置（`file`、`line`）は `base` のものを使う。

### AdviceとIntroductionの制約

合成しても、各PointcutのAdvice制約は残る。たとえばmoduleとcallの和集合へBeforeは適用できるが、Afterを適用すると、module側の制約により `ArgumentError` になる。`Except` では、Adviceを受けるのは `base` が選ぶjoinpointだけなので、`base` の制約だけが残り、`exclude` の制約は残らない。実際に選択した構文にも、[対応範囲](#対応範囲)の制約を適用する。

Aroundは、結果がcallまたはfunction executionだけになると判定できる合成に使える。`PC(:call_function) & @PointcutXPath("//call")` のような絞り込みは使えるが、任意のXPathとの和集合は、XPath側の構文の種類を保証できないため拒否される。`Except` の結果の種類は `base` の種類で判定するため、`Except(PC(:call_function), PC(:module))` には使えるが、`base` が任意のXPathなら拒否される。

`Introduction` は、structだけを選ぶと判定できる合成を受け取る。`Except` は `base` がstructだけを選ぶと判定できる場合に受け取る。条件は[generatorが受け取る情報](introductions.md#generatorが受け取る情報)を参照する。

### XPath文字列へ変換する

`to_xpath(pc)` は、同じjoinpointの集合を選ぶXPathを表せる場合に文字列を返す。XPath 1.0には `except` がないため、`Except` は `exclude` の述語を `not(...)` で否定した述語で表す。和集合は入れ子にせず、`(A) | (B) | (C)` のように全項を並べた1つの列にする。積集合や `Except` の述語の中では、和集合を `(p1) or (p2)` の列にする。文字列が同じになる項は1つにまとめる。XPathの結果は文書順に並ぶので、合成Pointcutでは返す順序が `weave` や `select_joinpoints` と異なることがある。次のPointcutは変換できず、`ArgumentError` になる。この制約は文字列への変換だけに適用され、`weave` や `Introduction` での選択には影響しない。

- 独自のPointcut型
- 任意のXPathを含む積集合と `Except`
- 範囲に `@PointcutXPath` を含む `Within`。条件付きPointcutや入れ子の `Within` を通したものも含む
- [実行時の条件](#実行時の条件)
- 名前・prefix・型の構文に、XML 1.0の文字範囲外の文字（tab・改行・復帰以外の制御文字、U+FFFE、U+FFFF）か不正なUTF-8を含むもの。この項目だけは、名前をXMLの文字列にできないため、`select_joinpoints`・`preview_weave`・`weave` の選択でも同じ `ArgumentError` になる

変換した文字列は、libxml2の再帰の上限の内側で評価できる必要がある。和集合は平らな列になるので、書いた入れ子の形によらず、異なる項が約900個までなら上限を超えない。積集合や `Except` を鎖状に重ねたものには、この上限が今も働く。`weave` や `select_joinpoints` の選択は合成Pointcutをこの文字列に変換せずに行うので、上限の影響を受けない。

## 文字列として保存して読み戻す

Pointcutは `string(pc)` や `repr(pc)` でJuliaのコードとして書き出し、`parse_pointcut(text)::Pointcut` でその文字列を評価せずに読み戻す。REPLや `print` でPointcutを表示したときも、同じ文字列が表示される。書き出した文字列は `using AspectWeaver` の後にJuliaで評価しても同じPointcutになる。

```julia
using AspectWeaver

pc = (PC(:call_function; pattern=:load_item) |
      PC(:call_function; pattern=:save_item)) & Tagged(:tracked)
text = string(pc)
restored = parse_pointcut(text)
@assert string(restored) == text
println(text)
```

### 出力文字列の読み方

上の例で `println(text)` が表示する文字列は次のとおりである。REPLで `text` をそのまま表示すると、Stringの表示用に外側の引用符とエスケープが加わる。形式の中身を読むときは `println` を使う。

```text
((PC(:call_function; pattern=:load_item, argc=nothing, file="", line=0) | PC(:call_function; pattern=:save_item, argc=nothing, file="", line=0)) & Tagged(:tracked))
```

| 表記 | 読み方 |
| :--- | :--- |
| `PC(:call_function; ...)` | 関数呼出しを選ぶPointcut。先頭のSymbolが[種類（kind）](#Pointcut-factory)、`;` の後がその設定 |
| `pattern=:load_item` | 名前をSymbolで完全一致させる。`pattern="load"` ならStringによる部分一致、`pattern=nothing` なら名前の制約なし |
| `argc=nothing` | 呼出しの位置引数の個数を制限しない。`argc=2` なら位置引数が2個の呼出しを選ぶ |
| `file="", line=0` | Pointcutの宣言位置が未指定。値があれば診断用の宣言位置を保存する。織込み対象のファイルや行を絞る条件ではない。対象の位置で絞るには `InSourceFile`・`AtSource` を使う（[ソースのファイルと行で絞る](#ソースのファイルと行で絞る)） |
| `(a \| b)` / `(a & b)` | 二つのPointcutの和集合／積集合。括弧は組み合わせた構造を表す |
| `Except(a, b)` | `a` から `b` を除いた差集合 |
| `(pc & Tagged(:tracked))` | `pc` の選択結果をタグ条件で絞る。右辺がPointcutの場合の積集合と、条件を追加する場合とを区別する |

`NamePrefix("load_")`、`ModulePath((:App, :Storage))`、`Within(scope)` も `&` の右側に現れる条件である。意味は[条件を組み合わせる](#条件を組み合わせる)を参照する。XPathで作ったPointcutは、たとえば `PC(:xpath; xpath="//call", file="", line=0)` と出力される。

出力は、省略された設定も含めて一定の表記にそろえたcanonical形式である。

### 引数条件と構文データの読み方

関数本体を選ぶPointcutに引数条件を付けると、`args` に `ArgumentSpec` が出力される。次の例は、`work(x::Vector{Int})` という引数宣言を持つ関数を選ぶ。

```julia
using AspectWeaver

pc = PC(:execution_function; pattern=:work, args=[AType(:(Vector{Int}), :x)])
println(pc)
```

```text
PC(:execution_function; pattern=:work, args=ArgumentSpec[ArgumentSpec(:normal, :x, :(Vector{Int}), false, false, nothing)], file="", line=0)
```

`ArgumentSpec` の六つの値は、次の順で引数条件を表す。照合の詳細は[関数の引数条件](signatures.md)を参照する。

| 位置・フィールド | 例の値 | 意味 |
| :--- | :--- | :--- |
| 1. `kind` | `:normal` | 位置引数。キーワード引数は `:kw` |
| 2. `symbol` | `:x` | 引数名。`nothing` なら名前の制約なし |
| 3. `type` | `:(Vector{Int})` | `Vector{Int}` という型の構文。`nothing` なら型の制約なし |
| 4. `isvariadic` | `false` | `...` を付けない通常の引数。`true` なら可変長引数 |
| 5. `hasdefault` | `false` | 既定値のない引数。`true` なら既定値あり。既定値そのものは比較しない |
| 6. `expression` | `nothing` | 元の引数構文を保存する欄。`AType` などの条件ヘルパーから作る場合は `nothing` |

型式などの値は次のようにJuliaの式で書く。読み戻すときは名前を解決せず、式も実行しない。

| 表記 | 保存するデータ |
| :--- | :--- |
| `ArgumentSpec[...]` | 要素型が `ArgumentSpec` のVector。要素型が `Any` なら `Any[...]` と書き、ほかの要素型も `Symbol[...]` のように付ける |
| `:(Vector{Int})` | 型式などの構文。quoteした式で書き、書かれた式をそのままデータとして復元する |
| `Symbol("load!")` | `:name` の形で書けない名前のSymbol |
| `UInt8(2)`、`Float32(1.5)` | `Int` と `Float64` 以外の数値。`Int` と `Float64` は `2` や `1.5` のように数だけで書く |

`args=nothing` は引数制約なし、`args=ArgumentSpec[]` は引数宣言数ゼロを表す。独自のオブジェクトなど、上の表にない値も表示はできるが、`parse_pointcut` で読み戻すと `ArgumentError` になる。行番号の情報を含むブロックも同様である。quoteした式の中の `Int8(1)` のような数値は、表示すると `1` になり、`Int` として読み戻される。quoteした式の中の識別子でも演算子でもないSymbol（`Val{:var"a b"}` の `:var"a b"`）は `:var"..."` の形で書き出し、同じSymbolとして読み戻す。左に連なる同じ演算子の連鎖と条件の連鎖は、括弧を入れ子にせず `(a | b | c)` や `(pc & Tagged(:x) & Tagged(:y))` の形で書き出す。parserが別の名前に正規化するSymbol（`:·`、`:µ`）のように、書き出しても同じ式として読み戻せない式は、表示では `:($(…))` の形で示し、`parse_pointcut` はその文字列を `ArgumentError` で拒否する。

### 読み戻しと制約

`parse_pointcut` は文字列をJuliaの構文として解析するが、評価はしない。読み取れるのは次のものだけである。

- keyword付きの `PC`（または `Pointcut`）
- `&`、`|`、`Except`
- 条件
- `Symbol("...")`、`ArgumentSpec(...)`
- quoteした式、tuple、Vector
- 数値とその変換

任意の関数呼出し、マクロ、名前解決、`eval` は行わない。不正な構文や未対応の値は `ArgumentError` になる。文字列は `PC(text)` ではなく `parse_pointcut(text)` に渡す。

入力サイズは1 MiB、構文のノード数は100000、入れ子の深さは128までに制限する。次のものを含む手書きの文字列は、解析の前に拒否する。

- コメント
- 文字列内の補間
- 文字列の外にある `begin` や `end` などのキーワード
- adjointの `'`
- `@`、`?`

`parse_pointcut` で読み戻せるPointcutを書き出した文字列は、これらを含まない。

editorの入力欄や共有の設定ファイルから読むときは、`limits` に `PointcutDSLLimits` を渡して、その呼出しだけ上限を厳しくできる。指定できるのは、入力のbytes数の `max_bytes`、ノード数の `max_nodes`、解釈の深さの `max_depth`、解析の前に見積もる入れ子の深さの `max_parse_depth` である。省いた項目は既定値（1048576、100000、128、512）のままになる。各値は1以上で既定値以下とし、既定値より大きい値は `ArgumentError` になる。`max_bytes` は文字の数ではなく、UTF-8のbytes数で数える。`max_parse_depth` は `Meta.parse` に渡す前に確かめる。構築途中のPointcut木にも深さの上限を適用する。上限超過を検出した時点で拒否するため、外側の構文の型エラーより深さ超過を先に報告する場合がある。読み戻した値は同じ上限で書き戻せることを確かめるので、読込みに成功した値は、書き出しても同じ上限に収まる。上限はその呼出しにだけ働き、同時に行う他の読込みには影響しない。

```julia
using AspectWeaver

limits = PointcutDSLLimits(max_bytes = 64 * 1024, max_nodes = 5000, max_depth = 64)
text = string(PC(:call_function; pattern=:load_item))
@assert parse_pointcut(text; limits) == parse_pointcut(text)
tight = PointcutDSLLimits(max_bytes = ncodeunits(text) - 1)
@assert try
    parse_pointcut(text; limits = tight)
    false
catch error
    error isa ArgumentError
end
```

`parse_pointcut` が返した値 `pc` では、`string(parse_pointcut(string(pc))) == string(pc)` が成り立つ。手書きの文字列は、空白や省略形をcanonical形式へ整えて書き出す。

### 条件だけを保存する

組込みの条件も `string(c)` や `repr(c)` で同じ形式の文字列になり、`parse_condition(text)::PointcutCondition` で評価せずに読み戻す。複数のPointcutで共有する条件を、仮のPointcutと組み合わせずに保存できる。読み取れる構文、入力サイズ・ノード数・深さの制限と `limits`、読み戻した値を書き戻せることの確認は `parse_pointcut` と同じである。`parse_condition` はPointcutなど条件以外の値を、`parse_pointcut` は `Tagged(:x)` のような条件だけの文字列を、どちらも `ArgumentError` で拒否する。

```julia
using AspectWeaver

shared = Tagged(:tracked)
text = string(shared)
restored = parse_condition(text)
@assert restored == shared && string(restored) == text
loads = PC(:call_function; pattern=:load_item) & restored
saves = PC(:call_function; pattern=:save_item) & restored
@assert parse_condition("Within(PC(:module))") == Within(PC(:module))
```

`CFlow` と `CFlowBelow` は、読み戻すたびに新しい状態を持つ（[実行時の条件](#実行時の条件)）。複数のPointcutで状態を共有するには、文字列を1度だけ読み戻し、その同じ値を各Pointcutに組み合わせる。

## 対応範囲

Pointcutで選ぶ対象には、専用のPointcutがある構文、XPathでXMLから選べる構文、選んでもAdviceを適用できない構文がある。XPathは元の構文木を表すXMLから要素を選ぶ。XPathを使っても、実行時の情報に基づく条件を追加したり、未対応構文へのAdvice適用を可能にしたりはしない。

### 専用PointcutとXML

専用Pointcutの対象には、call、execution、assignment、reference、update assignment、for、generator、module、structがある。`@PointcutXPath` はこの種類に限られず、AspectWeaverが構文木から作るXMLの要素や属性を選べる。

次の構文全体を表す専用XML要素はない。子に選択可能な要素があれば、個別に選べる。

| 構文 | 個別に選べる範囲 |
| :--- | :--- |
| `if`／`elseif`、`while` | 制御構文自体は選べない。条件式にある関数呼出しなど、XML要素になった子を選べる。短絡評価と連鎖比較の式全体は、明示した `:short_circuit`・`:chained_comparison` でだけ選べる |
| `try`／`catch`／`finally`、`let`、`return`／`break`／`continue` | 制御構文自体は選べない。式や関数呼出しなど、XML要素になった子を選べる |
| tuple、vector、連結式、内包表記 | 全体は選べない。XML要素になった要素やrange節は選べる |
| local／global、`const`、型assertion | 構文自体は選べない。XML要素になった子は選べる |

引用構文は別扱いである。`quote` と `inert` の中身は実行対象の子としてXMLに加えないため、引用式の中から選べない。

`using`、`import`、abstract type宣言、空の `function f end` にはXML要素がない。親の構文から子を選べても、親の構文全体にAdviceを適用したことにはならない。

macroの呼出しとmacro定義にはXML要素があり、`PC(:macro_call)` と `PC(:macro_definition)` でも選べる（[macroの呼出しと定義の選択](#macroの呼出しと定義の選択)）。macro呼出しを選んだとき、選択対象は元の呼出しである。macroが後から生成する構文は、元の呼出しを選んだだけでは対象にならない。

### XMLから選べない実行時の情報

XPathで選べるのは、元の構文木に書かれた包含関係、名前、宣言された引数などである。実行時に決まる次の情報は選べない。

| 情報 | 静的選択の限界 |
| :--- | :--- |
| 呼出し時に選ばれるメソッド（多重ディスパッチ） | 呼出し名と引数の構文は分かるが、実引数の型で選ばれるメソッドは分からない |
| 呼出し先、引数の値や型 | 式を評価した結果は、実行前のPointcut照合に含まれない |
| `cflow`／`cflowbelow`、Taskをまたぐ呼出し履歴 | XPathのancestorは構文木の親子関係を示し、実行履歴は示さない |
| 下位型やオブジェクトの状態に基づく条件 | 実行時の受け手の型や状態をXPath条件にできない |
| `...` 展開後の引数個数 | `...` を含む呼出しでは個数を実行前に確定できず、`argc`条件を指定したPointcutに一致しない |

実行時の条件で対象を絞るには、[実行時の条件](#実行時の条件)を使う。

### XML要素を選べてもAdviceを適用できない場合

| 選択対象 | Pointcutで選べる範囲 | Advice適用の制約 |
| :--- | :--- | :--- |
| macroとmacroの呼出し | `PC(:macro_call)`・`PC(:macro_definition)` とXPathで選べる。専用マクロはない | 展開後に生成された処理を実行時に捕捉する機能ではない。macroの引数は書かれたまま探索するので、`@assert` のように引数の構文を文字列にするmacroでは、挿入したAdviceがその文字列に現れる |
| `@view`・`@simd`・`Threads.@threads`・`@kwdef` の直接の引数 | 引数の参照（`@view`）、for（`@simd`・`Threads.@threads`）、struct（`@kwdef`）を専用PointcutやXPathで選べる。`Threads.@threads` が内包表記を受け付けるJuliaでは、内包表記（型付きも）とその中のgenerator（`for` を重ねた場合は `:flatten` と内側のgenerator）も同じ扱いになる。`Base.@view` のように修飾した名前も同じ | マクロがその位置に決まった形の式を求めるため、直接の引数を包むAdviceとCFlowの入口は、weaveの時に `ArgumentError` になる。`strict=false` でも拒否する。引数の内側の式（`@simd for` の本体や `@threads` の内包表記の本体にある呼出しなど）は選べる。選んだ位置の制約は `outer_constraints` で調べられる（[外側のマクロの制約を調べる](inspection.md#外側のマクロの制約を調べる)） |
| `Base.@invoke`・`Base.@invokelatest` の直接の引数 | call、property参照、index参照、property・indexへの代入を選べる | 直接の引数を包むAdviceとCFlowの入口は、構文を保つため、`strict=false` でもweaveの時に `ArgumentError` になる。マクロ呼出し全体へのAdviceは適用できる。非修飾名とBaseのマクロを指す別モジュールの同名bindingも同じ制約を持つ |
| module／struct | 専用Pointcutがあり、XMLからも選べる | AST置換とAppendに加え、structはBeforeと終了時Advice（AfterReturningの値は `nothing`）、moduleはBeforeだけを使える。moduleはトップレベルから動かせないため、終了時Adviceは `Aspect` の作成時に `ArgumentError` になる。WithArgsと `proceed` のAroundは対象外 |
| broadcastの呼出し・演算・代入 | `f.(xs)`、`xs .+ ys`、`dest .= rhs`、`dest .+= rhs` を既存のcall／assignment／update assignment Pointcutで選べる | 引数情報を受け取らないAdviceは融合した式全体の最外側へ適用できる。融合途中の式への適用、WithArgs、Aroundは未対応（[broadcastの選択とAdvice](#broadcastの選択とAdvice)） |
| tuple／property destructuringの実行引数 | 関数引数のXML表現がある。分解する引数は、どちらも名前のない位置引数（`kind="normal"`、`name=""`）として記録する | WithArgsとAroundを使える。WithArgsは分解前の引数全体を受け取り、Aroundは `proceed` のたびに分解する |
| pipeなど、一つの構文位置が複数のjoinpointになる場合 | XPathや個別Pointcutが複数のjoinpointを選ぶことがある | WithArgsの引数情報を一つのjoinpointに結び付けられない場合は拒否する |

選択した位置の数とAdviceを適用した位置の数は、[診断](diagnostics.md)の `selected_count` と `applied_count` で区別できる。未対応構文の扱いはstrictと寛容モードで異なる（[診断](diagnostics.md)）。Aroundを適用できる対象は[Around](advices.md#Around)を参照。

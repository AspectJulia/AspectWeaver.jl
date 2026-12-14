# AspectWeaverの仕組み

[English](../en/architecture.md)

AspectWeaverは、Juliaのコードを実行する前に構文木（AST）を変換して、Adviceを組み込む。変換するのは `weave` で、結果を新しいASTとして返す。織り込んだコードが実行されるのは、返されたASTを評価したときである。

## 全体の流れ

`weave(input, aspects)` は、次の順に処理する。

1. **前処理**：入力をコピーし、以降の変更はすべてこのコピーに対して行う。`include` で読み込むファイルを展開する。`@attr` で付けた印は、選択に使うメタデータとして残す。`@attr` の内側のマクロは展開せず、出力を評価するときに評価先のModuleで展開する。
2. **Introduction**：structを選ぶIntroductionがあれば、そのstructの定義に宣言を加える。加えたメソッドも、次の選択の対象になる。
3. **選択**：ASTをたどってjoinpoint（Adviceを加えられる箇所）の索引を作り、各AspectのPointcutで位置を選ぶ。選んだ位置ごとに、どのAspectのどのAdviceを使うかをまとめる。
4. **印付け**：選んだ式を、Adviceの情報を持つ内部のノード（`:aj`）で包む。
5. **コード生成（emit）**：印の付いたノードごとにAdviceのgeneratorを呼び、返された式を組み合わせて、実行時のコードを作る。
6. **後処理**：内部のメタデータを取り除き、設定に従ってmodule名や行番号を整える。

`weave` は入力を変更しない。織り込んだコードを実行する費用は[素のJuliaとの性能比較](runtime-performance-current.md)、変換にかかる費用は[織込みの性能](weave-performance.md)で示す。

## joinpointとPointcut

joinpointは、Adviceを加えられる構文上の箇所である。関数の呼出し、関数本体の実行、代入、参照、ループ、module・structの定義などがjoinpointになる。Pointcutは、どのjoinpointを選ぶかを表す値である。

```text
 source                          joinpoints (kind, name, attributes)
 ------------------------------  -----------------------------------
 function work(x)                execution  name=work  argcount=1
     y = compute(x)              assign     name=y
                                 call       name=compute argc=1
     push!(log, y)               call       name=push!  argc=2
     y                           (a bare variable: no joinpoint)
 end

 @PointcutCallFunction(:push!)            -> call push!
 @PointcutExecutionFunction(:work)        -> execution work
 PC(:call_function) & Within(@PointcutExecutionFunction(:work))
                                          -> call compute, call push!
```

Pointcutは、名前（Symbolは完全一致、Stringは部分一致）や、引数の個数、型注釈などの静的な条件でjoinpointを選ぶ。Pointcutどうしは `|`（和）と `&`（積）で組み合わせられる。さらに、`Within`（ある構文の内側）、`Tagged`（`@attr` の印）、`ModulePath`（根からのmodule名の並び）で絞り込める。これらの条件は、どれも変換時に判定する。

`CFlow`・`RuntimeArgs`・`RuntimeIf`・`RuntimeTarget` などの[実行時の条件](pointcuts.md#実行時の条件)は、変換時には選択を狭めない。これらの条件は、織り込んだコードに判定（guard）として組み込まれ、実行のたびに評価される。

## joinpointの照合

変換時には、入力のASTからjoinpointの索引を作り、各AspectのPointcutで索引からjoinpointを選ぶ。各Pointcutの種類と引数は[Pointcut factory](pointcuts.md#Pointcut-factory)、条件の一覧は[条件を組み合わせる](pointcuts.md#条件を組み合わせる)にある。

### 二つの選択方法

選択の方法にはASTの走査とXML索引の二つがある。`weave` を1回呼ぶごとに、次の判断でどちらか一方を使う。

```mermaid
flowchart TD
    q1{{"すべてのPointcutが組込みの種類と条件だけか<br/>（NamePrefix、Tagged、ModulePath、<br/>組込みのPointcutのWithin、実行時の条件）"}}
    q2{{"入力に拡張したnodeの型がなく、<br/>select_joinpointsやpreview_weaveで<br/>調べる選択でもないか"}}
    walk["ASTの走査<br/>見つけた順にjoinpointに番号を付け、<br/>最も近い外側のjoinpointを記録する<br/>PointcutはJuliaの述語で判定する"]
    xml["XML索引<br/>joinpointごとに1つのXML要素を作り、<br/>ソースと同じ入れ子にする<br/>組込みのPointcutはto_xpathのXPathで、<br/>PointcutXPathは書かれたXPathで選ぶ"]
    q1 -->|はい| q2
    q1 -->|いいえ| xml
    q2 -->|はい| walk
    q2 -->|いいえ| xml
```

すべてのAspectのPointcutが組込みの種類と条件だけで書かれていれば、ASTを1回たどりながら、Juliaの条件判定でjoinpointを選ぶ。`CFlow` の入口に渡したPointcutも、この判断の対象になる。この走査では、どれかのPointcutが選びうる種類と名前の式だけをjoinpointとして取り出す。たとえば `push!` の呼出しだけを選ぶ場合、ほかの名前の呼出しは取り出さない。ただし、未対応の構文はすべてを取り出す場合と同じように検出して報告する。

1つでも `PointcutXPath`、独自のPointcut型、独自の条件を含む場合は、すべてのAspectをXML索引で選ぶ。XML索引ではjoinpointごとに要素（`call`、`function`、`assign` など）を作り、ソースの包含関係どおりに入れ子にする。組込みのPointcutは `to_xpath` が返すXPathで、`PointcutXPath` は書かれたXPathで要素を選ぶ。joinpointの取り出し方を拡張した型の値が入力のASTにある場合と、`select_joinpoints` や `preview_weave` で選択を調べる場合も、XML索引を使う。

組込みのPointcutの条件判定は、XPathが要素の属性を比べるのと同じ規則で値を比べる。そのため、どちらの方法でも、選ぶjoinpointとその順序は同じである。選んだjoinpointの番号、XML上のpath、種類は、[選択の調査](debugging.md)の `select_joinpoints` で確かめられる。

### joinpointの索引

索引はASTを根からたどって作る。親を子より先に、子を左から右の順にたどり、joinpointになる式を見つけた順に番号を付ける。各joinpointにはASTの中の位置と、最も近い外側のjoinpointを記録する。外側のjoinpointを順にたどると、joinpointの入れ子の木ができる。

```text
 source                        #  joinpoint          enclosing
 ----------------------------  -  -----------------  ---------
 function work(x)              1  execution work     -
     y = compute(x)            2  assign y           1
                               3  call compute       2
     push!(log, y)             4  call push!         1
     y                            (none: a bare variable)
 end
 function other(v)             5  execution other    -
     push!(v, a.b[1])          6  call push!         5
                               7  ref a   (a.b[1])   6
                               8  ref a   (a.b)      7
 end
```

上の表で、外側のjoinpointをたどると、次の木になる。

```mermaid
flowchart LR
    j1["1 execution work"] --> j2["2 assign y"]
    j2 --> j3["3 call compute"]
    j1 --> j4["4 call push!"]
    j5["5 execution other"] --> j6["6 call push!"]
    j6 --> j7["7 ref a（a.b[1]）"]
    j7 --> j8["8 ref a（a.b）"]
```

関数のexecutionは関数本体の式を位置とする。参照の名前は基底の変数名であり、`a.b[1]` では添字の参照とfieldの参照が、どちらも `a` という名前のjoinpointになる。`factory().b` のように基底が変数名でない参照は名前のない参照になり、基底の `factory()` の呼出しはその内側のjoinpointになる。

索引には、実行される式だけが入る。次の部分は走査しないか、joinpointにしない。

- 関数のsignature（引数名、型注釈、既定値）は走査しない。既定値の式に書いた呼出しはjoinpointにならない。引数の条件は、executionのjoinpointが持つsignatureの情報で照合する。`PC(:default_argument)` を含む選択のindexだけは、名前付き関数の既定値の右辺を1つのjoinpointにする。その内側は走査しない。
- 引用した式（`quote ... end`、`:(...)`）、`using`・`import`・`export`、moduleとstructの名前は走査しない。
- `let` と `for` の変数、内包表記のrange、`global`・`local`・`const` の宣言にある `=` は、代入のjoinpointにしない。右辺の式は走査する。
- `a[i] = v` や `p.x = v` の左辺は値を書き込む先であり、参照のjoinpointにはならない。
- 変数名だけの式やリテラルは、joinpointにならない。
- macroの呼出しはjoinpointになり、その引数は書かれたまま走査する。前処理で展開しないmacroが生成するコードは、索引に現れない。

1つの式が複数のjoinpointになる場合もある。`(a, b) = g(1)` はaとbへの2つの代入、`x |> f` は `|>` と `f` の2つの呼出しになる。これらのjoinpointはASTの同じ位置を指す。式の内側にあるjoinpointを外側から囲むのは、最初のjoinpointだけである。

`@generated function` の本体はexecutionのjoinpointになるが、本体の中は走査しない。本体は返す式を組み立てるコードであり、実行時に呼ばれる処理ではないからである。structの定義の中、展開していないmacroの中、別の関数の中に書いた `@generated` 関数と、本体に `@generated` を含む関数（`if @generated` など）は、選ぶと未対応として扱う。moduleに付けたdocstringは、ここでいう外側のmacroに数えない。`@generated` を直接包むdocstring（`@doc`）とBaseの `@inline` も外側のmacroに数えない。織込みではこれらを外して内側の定義を書き換え、同じmacroで包み直す。

### XML索引での選択

XML索引はjoinpointの索引と同じ走査で作るXML文書である。`weave` は、次のどれかに当てはまるときにXML索引を作り、XPathでjoinpointを選ぶ。

- Pointcutが `@PointcutXPath`（`PC(:xpath; xpath=...)`）を含む。`CFlow` の入口に渡したPointcutも対象になる。
- Pointcutが独自のPointcut型か独自の条件を含む。独自のPointcut型は `to_xpath` が返すXPathで選び、独自の条件は `condition_predicate` が返す述語で絞る。独自のPointcut型はソースの位置を持たなくてもよい。診断の位置は `AspectWeaver.pointcut_source(pc)` で読み、型が `file` と `line` のフィールドを持てばその値を、持たなければ `nothing` を返す。位置がない場合、メッセージには `unknown source` と表示する。
- 入力のASTに、`extract` のメソッドを独自に定義した型の値がある。この型は任意の要素をXMLに加えられるため、組込みの述語では選べない。
- `select_joinpoints`、`inspect_support`、`suggest_pointcuts`、`preview_weave` で選択を調べる。これらの結果には、XML上のpathが入る。

IntroductionのPointcutも、最初の3つのどれかに当てはまるときはXML索引で選ぶ。

走査でjoinpointを見つけるたびに、要素を1つ作り、最も近い外側のjoinpointが持つ要素に、子として加える。根は `joinpoint` 要素である。`begin` のブロック、`if`、リテラルのようにjoinpointにならない構文は要素にならず、その内側のjoinpointは外側のjoinpointの要素に直接入る。各要素の `_ajid` 属性には、joinpointの番号を入れる。ファイル名と行番号は属性にせず、番号ごとに別の表へ記録する。この表は、診断と `select_joinpoints` の結果で位置を示すのに使う。

| 要素 | joinpoint | 主な属性 |
| :--- | :--- | :--- |
| `function` | 関数のexecution | `name`、`syntax`（`arrow`・`anonymous-function`・`do`）、`argcount`、引数ごとの `arg1_kind`・`arg1_name`・`arg1_hasname`・`arg1_type`・`arg1_variadic`・`arg1_default` |
| `call` | 呼出し | `name`、`argc`（`...` を含む呼出しにはない）、`parallel`（dotted呼出し）、`ref`（`obj.m(x)` の `.m` のような名前の続き） |
| `assign` | 代入、update assignment | `name`、`type`（型注釈）、`op`（`+=` の `+`）、`parallel`（`.=` など）、`ref` |
| `ref` | 配列とfieldの参照 | `name`（基底の変数名）、`ref`（`a.b[1]` なら `%.b[]` のような参照の形） |
| `for` | forとgenerator | `iterc`（rangeの数）、`comprehension`（generatorのとき） |
| `module`／`struct` | moduleとstructの定義 | `name`、moduleの `bare`（`baremodule`）、structの `mutable` |
| `macro`／`macrocall` | macroの定義と呼出し | `name` |

どの要素にも、`@attr` で付けた印が空白区切りで `attr` 属性に入る。型注釈などの構文は、`s:Int` のように種類を表す接頭辞を付けた文字列で入る。上の索引の例をXMLにすると、次の文書になる。`function` 要素にある引数ごとの属性は `...` で省略した。

```text
<joinpoint>
  <function name="work" argcount="1" ... _ajid="1">
    <assign name="y" _ajid="2">
      <call name="compute" argc="1" _ajid="3"/>
    </assign>
    <call name="push!" argc="2" _ajid="4"/>
  </function>
  <function name="other" argcount="1" ... _ajid="5">
    <call name="push!" argc="2" _ajid="6">
      <ref name="a" ref="%.b[]" _ajid="7">
        <ref name="a" ref="%.b" _ajid="8"/>
      </ref>
    </call>
  </function>
</joinpoint>
```

要素の入れ子はjoinpointの入れ子の木と同じである。そのため、XPathの軸はjoinpointの包含関係をたどる。

```text
 XPath                                                     selected _ajid
 --------------------------------------------------------  --------------
 //call[@name='push!']                                     4, 6
 //function[@name='work']//call[@name='push!']             4
 //call[@name='push!'][ancestor::function[@name='other']]  6
 //call[@name='push!']/ref                                 7
```

`//function[@name='work']//call` は `work` の要素の子孫をたどるので、`work` の本体にある呼出しだけを選ぶ。`[ancestor::function[@name='other']]` は、外側に `other` のexecutionがある要素に絞る述語である。`/ref` は直接の子だけをたどるので、`a.b[1]` の参照（7）を選び、その内側の `a.b`（8）は選ばない。

XPathが選んだ要素は、`_ajid` の番号でASTの位置に戻す。索引は番号ごとに、ASTの位置とjoinpointの値（名前や引数の式を持つ値）を記録している。位置は、根の式から引数の番号をたどった並びである。この例の入力は、行番号のnodeと2つの関数定義を並べた `:toplevel` の式である。`(4, 2, 3)` は、4番目の引数（`function other`）の2番目の引数（本体）の、3番目の引数を指す。

```text
 _ajid  position      joinpoint        expression at the position
 -----  ------------  ---------------  --------------------------
 1      (2, 2)        execution work   body of work
 4      (2, 2, 5)     call push!       push!(log, y)
 6      (4, 2, 3)     call push!       push!(v, a.b[1])
 7      (4, 2, 3, 3)  ref a            a.b[1]
```

XPathは `_ajid` を持つ要素だけを選ばなければならない。根の `joinpoint` 要素（`/joinpoint`）や属性（`//call/@name`）を選ぶと、`ArgumentError` になる。選んだ後の処理は走査の場合と同じで、[選択からAdviceの層へ](#選択からAdviceの層へ)のとおりに位置ごとにまとめる。

### XPathと組込みのPointcutの合成

XML索引では、合成したPointcutを部分ごとに要素の集合として評価する。1つのXPathの文字列にまとめてから評価するのではない。

- 組込みのPointcutと独自のPointcut型は、`to_xpath` が返すXPathを文書に適用する。`@PointcutXPath` は、書かれたXPathをそのまま適用する。
- `pc & 条件` は、`pc` の要素を候補とし、各候補で `self::*[述語]` を評価する。述語は `condition_predicate` が返す文字列で、たとえば `NamePrefix("pu")` なら `@name and starts-with(@name, 'pu')` である。実行時の条件は、ここでは満たすものとして扱う。
- `Within` は、範囲のPointcutを先に1回選び、選んだ要素の番号を集めておく。候補の祖先にその番号の要素があれば、候補を残す。候補自身は範囲に含めない。
- `a | b` と `a & b` は、両側の要素を `_ajid` の番号順に並べ、和または積を作る。

次の図は、次のPointcutを上のXML文書で評価したものである。

```julia
using AspectWeaver
using AspectWeaver.Weaving: PC, Within

pc = (PC(:call_function; pattern=:push!) &
      Within(@PointcutXPath("//function[@name='work']"))) |
     @PointcutXPath("//call[ref]")
```

```mermaid
flowchart TD
    u["和（|）<br/>番号順に合わせる → 4、6"]
    f["PC(:call_function; pattern=:push!)<br/>& Within(範囲) → 4"]
    x2["@PointcutXPath<br/>//call[ref] → 6"]
    b["基のPointcut<br/>to_xpath：//call[@name='push!'] → 4、6"]
    w["Withinの範囲を1回選ぶ<br/>@PointcutXPath：//function[@name='work'] → 1<br/>祖先に1がある候補 → 4"]
    u --> f
    u --> x2
    f --> b
    f --> w
```

同じXPathの文字列と同じ形の合成は、1回の `weave` の中で一度だけ評価し、別のAspectや `Within` の範囲でも結果を使い回す。`prepare_inspection_context` で作った `InspectionContext` は、XML文書と評価の結果を保持し、`suggest_pointcuts`、`select_joinpoints`、`preview_weave` の呼出しをまたいで使い回す。ただし、Introductionを渡した `preview_weave` は、structを変えた後のASTで索引を作り直す。

`to_xpath(pc)` は、組込みのPointcutを1つのXPathの文字列に変換する。この文字列は `weave` が要素を選ぶ手順とは別のもので、[選択の調査](debugging.md)や保存に使う。

| Pointcut | `to_xpath` の結果 |
| :--- | :--- |
| `pc = PC(:call_function; pattern=:push!)` | `//call[@name='push!']` |
| `PC(:assignment; pattern=:y)` | `//assign[@name='y']` |
| `pc & NamePrefix("pu")` | `(//call[@name='push!'])[@name and starts-with(@name, 'pu')]` |
| `pc \| @PointcutXPath("//ref[@name='a']")` | `(//call[@name='push!']) \| (//ref[@name='a'])` |
| `pc & Within(PC(:execution_function; pattern=:work))` | `(//call[@name='push!'])[ancestor::*[self::function[@name='work']]]` |
| `pc & PC(:execution_function; pattern=:work)` | `//*[(self::call[@name='push!']) and (self::function[@name='work'])]` |
| `pc & @PointcutXPath("//function//call")` | `ArgumentError` |
| `pc & Within(@PointcutXPath("//function[@name='work']"))` | `ArgumentError` |

和は、入れ子にした `|` も含めて、1つの平坦な `(A) | (B) | (C)` の形に変換する。文字列が同じ項は1つにまとめるため、同一の項どうしの和は、その1項だけの形になる。積の述語の中の和も、同じく平坦な `or` で結ぶ。

積と `Within` は、候補の要素そのものについての述語で表す。組込みの選択器 `//call[...]` は候補の要素について `self::call[...]` と書き、述語の中では積を `and`、和を `or` で結び、`Within` は `ancestor::*[...]` の中に範囲の述語を置く。各部分は1回だけ現れるので、入れ子を深くしても文字列は深さに比例して長くなるだけである。`@PointcutXPath` や独自のPointcut型の文字列は、要素についての述語に書き換えられない。要素の集合に含まれるかを `count(. | (X)) = count((X))` で調べると、候補の要素ごとに `X` を評価し直すことになり、`.//call` のように候補からの相対パスを書いたXPathでは候補ごとに意味が変わって、`weave` の選択と同じ結果になる保証がない。そのため、積の片方に `@PointcutXPath` や独自のPointcut型がある場合と、`Within` の範囲に `@PointcutXPath` がある場合は、`to_xpath` が `ArgumentError` になる。`weave` と `select_joinpoints` は文字列に変換せずに部分ごとに評価するので、これらのPointcutでも選べる。

### 1つのjoinpointでの判定

組込みのPointcutは各joinpointを次の順に調べ、条件を満たさない時点で除く。`Within` の範囲は、候補を調べる前に入力全体から1回だけ選ぶ。次の図は、上の索引で `push!` の呼出しのうち `work` の本体にあるものを選ぶ例である。

```text
 pc = PC(:call_function; pattern=:push!) &
      Within(@PointcutExecutionFunction(:work))

 1. select the scope first: @PointcutExecutionFunction(:work) -> {1}
 2. check each joinpoint in walk order; stop at the first "no"

  #  kind is call?  name is push!?  argc  enclosing chain     result
  -  -------------  --------------  ----  ------------------  ------
  1  no (execution)                                           -
  2  no (assign)                                              -
  3  yes            no (compute)                              -
  4  yes            yes             any   4 -> 1: in {1}      SELECT
  5  no (execution)                                           -
  6  yes            yes             any   6 -> 5: not in {1}  -
  7  no (ref)                                                 -
  8  no (ref)                                                 -
```

1. **種類**：Pointcutの種類と同じ種類のjoinpointだけが候補になる。
2. **名前**：Symbolは完全一致、Stringは部分一致で照合し、`nothing` は名前を問わない。`xs .+ ys` のようなdotted演算子の呼出しは、`+` という名前で照合する。名前のない呼出し・参照・代入は `nothing` と空のString `""` にだけ一致する。`PC(:execution_function)` は名前のない関数を選ばない。無名関数は[元構文による無名関数の選択](pointcuts.md#元構文による無名関数の選択)の種類で選ぶ。
3. **構文上の属性**：呼出しに渡す位置引数の数（`argc`）、executionの引数条件（`args`）、代入の型注釈などを比べる。`...` を含む呼出しは個数が決まらないため、`argc` を指定したPointcutに一致しない。
4. **条件**：`NamePrefix` は名前の先頭、`Tagged` は `@attr` の印を調べる。`ModulePath` は選んだmoduleとその外側のmoduleの名前が根から順にすべて一致するかを調べる。`Within` は外側のjoinpointを順にたどり、範囲のPointcutが選んだjoinpointがあるかを調べる。joinpoint自身は範囲に含めない。実行時の条件は、この段階では満たすものとして扱う。

### 和・積・条件の合成

合成したPointcutは、部分ごとに選んだ結果を組み合わせる。

- `a | b` は、どちらかが選んだjoinpointを選ぶ。両方が同じjoinpointを選んでも、結果には1回だけ入る。
- 右辺がPointcutの `a & b` は、両方が選んだjoinpointを選ぶ。比べるのはjoinpoint自体である。`(a, b) = g(1)` のaへの代入とbへの代入は、同じ式でも別のjoinpointなので、`PC(:assignment; pattern=:a) & PC(:assignment; pattern=:b)` は何も選ばない。
- 右辺が条件の `pc & c` は、`pc` の結果を条件で絞る。条件の `&` を続けると、1つの条件の並びにまとまり、すべてを満たすjoinpointが残る。
- `Except(base, exclude)` は、`base` が選んだjoinpointの番号から、`exclude` が選んだ番号を除く。`&` と同じくjoinpoint自体を比べ、`base` の結果が空でも `exclude` を評価する。`exclude` は静的なPointcutに限り、実行時の条件を含むと構築時に `ArgumentError` になる。
- 同じ形のPointcutの結果は1回の `weave` の中で一度だけ計算し、別のAspectや `Within` の範囲でも使い回す。

単独のPointcutの結果は走査でjoinpointを見つけた順に並ぶ。`|`、`&`、`Except` の結果はjoinpointの番号順に並ぶ。両者が異なるのは、1つの式が複数のjoinpointになり、その内側にもjoinpointがある場合だけである。

`base` が実行時の条件を含む `Except` では、`exclude` が選んだjoinpointを変換時に除くため、そこにはguardもAdviceも織り込まない。残ったjoinpointでは `base` のguardをそのまま使う。

`to_xpath` は、XPath 1.0に `except` がないため、`Except` を `base` の述語と `exclude` の述語の否定を `and` で結んだ `//*[(base) and not(exclude)]` の形で表す。たとえば `Except(PC(:call_function), pc)` は `//*[(self::call[true()]) and not(self::call[@name='push!'])]` になる。積と同じく、`base` と `exclude` がどちらも、文書の根から評価する組込みの選択器と条件だけでできている場合に限って変換する。

### 変換時の選択と実行時の判定

実行時の条件を含むPointcutでは、条件を除いた部分で選び、選んだjoinpointごとに判定式（guard）を作る。次の図は、`pc = (PC(:call_function) & RuntimeArgs(:Int)) | PC(:call_function; pattern=:g)` を `g(x); h(x)` に適用した例である。

```mermaid
flowchart TD
    subgraph weave["変換時"]
        sel["RuntimeArgsを真とみなして選ぶ<br/>→ g(x)、h(x)"]
        gg["g(x)のguard<br/>RuntimeArgs または 真 = 真"]
        gh["h(x)のguard<br/>RuntimeArgs または 偽 = RuntimeArgs(:Int)"]
        sel --> gg
        sel --> gh
    end
    subgraph run["実行時（層に入るたび）"]
        rg["g(x)：判定しない<br/>Adviceを必ず実行する"]
        rh{{"h(x)：RuntimeArgs(:Int)を判定"}}
        yes["この層のAdviceを実行する"]
        no["この層のAdviceを飛ばし、内側へ進む"]
        rh -->|真| yes
        rh -->|偽| no
    end
    gg --> rg
    gh --> rh
```

guardはPointcutの構造をそのまま論理式にしたものである。`|` は「または」、`&` は「かつ」になる。そのjoinpointを変換時に選ばない部分は偽、実行時の条件を持たずに選ぶ部分は真になる。guardが真に定まったjoinpointには、実行時の判定を組み込まない。判定はAspectの層に入るたびに行い、偽ならその層のAdviceを飛ばして内側へ進む。

`CFlow` と `CFlowBelow` の入口に渡したPointcutも、変換時に選ぶ。選んだ入口のcall／executionには、Adviceがなくても、実行中であることを数える処理を組み込む。対象の位置のguardは、この数を参照する。この入力に対象の位置がなくても、入口にはこの処理を組み込む。実行時の条件を付けられる構文と制約は[実行時の条件](pointcuts.md#実行時の条件)にある。

### 選択からAdviceの層へ

選んだjoinpointは、AST上の位置ごとにまとめてから、Adviceの層にする。たとえば、優先順位の高い順にAspect AとBがあり、Aがjoinpoint 3と4を、Bがjoinpoint 4を選ぶとする。joinpoint 3の位置にはAの層が1つでき、joinpoint 4の位置にはAを外側、Bを内側とする2つの層ができる。

- Aspectは優先順位の高い順に処理し、選んだjoinpointの位置ごとに、Advice・Pointcut・joinpointの情報・guardを追加する。先に追加したAspectほど外側の層になる。
- 1つのAspectが同じ式の複数のjoinpoint（`x |> f` の2つの呼出しなど）を選ぶと、Adviceはjoinpointごとに1回ずつ働く。
- 同じ位置に異なる種類のjoinpointを選ぶと、エラーになる。
- 選んだjoinpointにAdviceを適用できない場合（broadcastへのWithArgsなど）、strict modeではエラー、non-strict modeでは[診断](diagnostics.md)を残してその位置を省く。

この後の印付けとコード生成では、位置ごとにまとめたこの情報を使う。

## AdviceとAspectの層

Aspectは、1つのPointcutとAdviceの組である。選んだ位置では、Aspectごとに1つの層を作り、優先順位の高いAspectほど外側の層になる。次の図は、呼出し `compute(x)` を2つのAspectが選んだ場合の層である。

```mermaid
sequenceDiagram
    participant S as 呼出しの位置
    participant A as Aspect Aの層（外側）
    participant B as Aspect Bの層（内側）
    participant F as 元の呼出し compute(x)
    S->>A: 層に入る
    Note over A: Before A
    Note over A: Around A
    A->>B: proceed()
    Note over B: Before B
    B->>F: 呼び出す
    F-->>B: 戻り値または例外
    Note over B: AfterReturning B／AfterThrowing B／After B
    B-->>A: proceed()の結果
    Note over A: AfterReturning A／AfterThrowing A／After A
    A-->>S: 結果
```

Adviceのgeneratorは、Adviceを適用する位置ごとに変換時に1回呼ばれる。generatorはjoinpointの情報（名前・引数の式など）を受け取り、実行時に呼ぶ関数を表す式を返す。WithArgsのAdviceは、実行時に引数の値を受け取る。引数情報の形式（`:typed`・`:mutable`）は[呼出しのWithArgs](calls.md)、合成の規則は[Advice](advices.md)と[returnと例外](control-flow.md)にある。

コード生成では、元の評価順とスコープを保つようにコードを組み立てる。呼出しでは引数を元の位置で一度だけ評価する。関数本体では、return、finally、戻り値の型変換といった、関数の境界でJuliaが行う動作を保つ。

## Introduction

Introductionは、選んだstructに宣言を加える。変えるのは `weave` が返すASTの中の定義であり、既存の型（DataType）は変更しない。

```text
 input                         Introduction(PC(:struct; pattern=:Point), gen)
 ---------------------------   ------------------------------------------------
 Base.@kwdef struct Point       gen(target) returns declarations, e.g.
     x::Int                       norm1(p::Point) = abs(p.x) + abs(p.y)
     y::Int                       IntroducedSupertype(:AbstractPoint)
 end                              IntroducedField(:(label::String = ""))

 output
 ------------------------------------------------
 Base.@kwdef struct Point <: AbstractPoint      (supertype and field added
     x::Int                                      where the rules allow them)
     y::Int
     label::String = ""
 end
 norm1(p::Point) = abs(p.x) + abs(p.y)          (methods placed beside it)
 Point(x, y), Point(x::Int, y::Int)            (original-arity constructors
                                                 fill the label default)
```

Introductionは選択より前に適用する。そのため、加えたメソッドも同じ `weave` の中でAdviceの選択対象になる。親型とfieldを加えられる条件、constructorの扱い、衝突の検査は[Introduction](introductions.md)にある。

## 登録とソースの読込み

`setupasp` は、Aspectの一覧をmoduleに登録し、`@asp` や `asp_src` などの変換用のマクロと関数を作る。これらも同じ `weave` を呼び、結果をそのmoduleで評価する。`@useasp` と `include_weaved` は、ソースファイルを読み込みながら織り込む。手順は[トップレベルの織込み](weave.md)と[ソース読込み](source-api.md)にある。

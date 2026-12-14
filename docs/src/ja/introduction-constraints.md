# Introductionの制約と衝突判定

[English](../en/introduction-constraints.md)

[Introduction](introductions.md)でfieldとメソッドを導入するときの、constructorの扱いと衝突の検査の詳しい規則をまとめる。基本の使い方は[Introduction](introductions.md)を参照する。導入が `ArgumentError` で拒否された理由を調べるときに使う。

## fieldの導入とconstructor

### 元のfield数のconstructor

元のfield数のconstructorは、Juliaが元のfieldに対して自動定義するものと同じ形にする。`S(x, y)` に加え、型注釈のあるfieldがあれば `S(x::Float64, y::Int)` も定義する。parametricなstructでは `S{T}(x)` と、すべての型引数がfieldの型に現れる場合の `S(x::T) where {T}` を定義する。Juliaと同じく、そうした型引数のboundに現れる型引数も現れるものとみなす。たとえば `S{T, V <: AbstractVector{T}}` の `T` は、fieldの型が `V` だけでも引数から定まる。後者は、Juliaの自動定義と同じく、引数から定まった型引数で `S{T}(...)` を呼ぶ。そのため、元のコードの位置引数による呼出しと、利用者が定義したouter constructorへのdispatchは変わらない。ソースに同じsignatureのouter constructorがある場合は、その定義が自動定義を置き換えていたので、対応するconstructorは定義しない。fieldのない `Base.@kwdef` のstructには定義しない。`S()` はkeyword constructorが受け付けるためである。fieldの名前が型の名前と同じでも、これらのconstructorは型を呼ぶ。導入したparametricなconstructor `S{T}(x)` は、Juliaの自動定義と同じく受け手を `Type{S{T}} where {T}` と注釈したcallable objectのメソッドとして定義するため、そのexecution joinpointの名前は `S{T}` ではなく、受け手の型の構文を含む生成名になる。選択するには `pattern="Type{S{T}}"` のような部分一致のStringを使う。

同じsignatureのouter constructorが条件分岐の中にある場合は、その定義が実行されるかを区別する。条件がリテラルの `true` または `false` なら、実行される枝だけをconstructor省略の根拠にする。`@static if` も同じ規則に従う。それ以外の条件式は評価しない。その枝の定義が元のfield数のconstructorと同じsignatureを持ち、対応する無条件の定義もない場合は、field導入を `ArgumentError` で拒否する。

これらのconstructorはstructの後に定義し、fieldの型と型引数のboundをstructから読む。そのため宣言の型の式はstructの定義だけが評価し、評価の回数と順は導入のない場合と同じになる。引数の注釈は評価後のfieldの型になる。評価ごとに違う型を返すfieldの型の式だけは違いうる。parametricなstructの自動のouter constructorのためにfieldの型を再び評価するloweringの版（例えばJulia 1.10）では、Juliaはそのconstructorを後の評価の結果で注釈するが、元のfield数のconstructorはstructのfieldの型を使う。

fieldを導入すると、自動定義の位置引数constructorのsignatureが変わる。変更後の自動定義と同じsignatureのconstructorがソースにあると、その定義が自動定義を置き換え、元のfield数のconstructorがそれを呼ぶことになる。例えば `S(x::Int, y::Int) = S(x + y)` のあるstructに1つfieldを導入すると、`S(1)` は `S(1, 0)` を経て再帰し続ける。このため、fieldを変える前に照合し、登録の位置とstructの名前を付けた `ArgumentError` で拒否する。既定値やvarargsで作るarityも照合する。

利用側から見ると、元のfield数の呼出しは新しいouter constructorを経由し、`methods(S)` の結果も変わる。generatorが返すconstructorのsignatureが元のfield数のconstructorと同じ場合は、衝突として拒否する。

### inner constructorを持つstruct

inner constructorを持つstructでは、`new(...)` の引数の数が元のfield数と一致する場合だけfieldを導入できる。引数をsplatする `new(args...)`、field数と異なる個数の `new`、`new` を生成するかもしれないmacroを本体に書いた場合は `ArgumentError` にする。本体で使えるmacroは、`@assert` や `@inbounds` など `new` を生成しないBaseのmacroに限る。Baseのmacroとみなすのは、無修飾の名前か `Base.` で修飾した名前だけである。`Helpers.@inline` のように他のmoduleで修飾したmacroは、名前が同じでも拒否する。`Base.@kwdef` で包んだstructにinner constructorがある場合も拒否する。`@kwdef` が作るkeyword constructorは、増えたfieldの数の位置引数を受け取るconstructorを呼ぶ。拒否するのは、そのconstructorがinner constructorにないためである。

`@generated` で定義したinner constructorを持つstructへのfield導入も、`ArgumentError` で拒否する。生成関数が返す `Expr(:new, ...)` は、ソース内の `new(...)` と同じ方法では書き換えられないためである。メソッドだけの導入は可能である。

### 既定値の評価

既定値は `Base.@kwdef` と同じ順に評価する。元のfieldと、先に導入したfieldの値をその名前で参照できる。inner constructorでは、Juliaの `new` と同じく、まず `new{...}` の型引数の式を評価する。次に元の引数を順に評価し、それぞれをfieldの型に変換してから次の引数へ進む。既定値はその後に評価し、変換後のfieldの値を参照する。既定値の式で、元のfieldと同じ名前は、inner constructorの引数やローカル変数ではなくfieldの値を指す。先に導入したfieldの名前は、そのfieldの値を指す。`Base.@kwdef` と同じく、自分自身と後に導入するfieldの名前は外側の意味（global変数、inner constructorの引数やローカル変数）で読む。例えば `IntroducedField(:(a::Int = a + 1))` の右辺の `a` は、同じ名前のglobal変数を指す。`IntroducedField(:(state = $state))` のように既定値へ補間したオブジェクトは複製せず、すべてのインスタンスが同じオブジェクトを参照する。`state = Ref(0)` のように構文で書いた既定値は、呼出しごとに評価する。parametricなstructの元のfield数のconstructorでは、既定値の式で型parameterの名前も参照でき、呼ばれた型のそのparameterの値を指す。Juliaが静的parameterとして束縛しないparameter（例 `Lower{A <: Integer, B >: A}` の `B`）も、同じく呼ばれた型の値を指す。

### `@kwdef` と `const` のfield

`@kwdef` で包まれたstructは、メソッドの導入でも選べる。導入したメソッドはmacroの横に置かれる。元のfield数のconstructorと、inner constructorの書き換えた本体も、通常のweavingを受ける。

mutable structの `const` を付けたfieldも、ほかのfieldと同じに数える。constructorとfieldの導入は `const` のないmutable structと同じに動き、元のfieldの `const` は導入後も残る。`IntroducedField` で導入したfieldは `const` にならない。immutableなstructの `const` のfieldはJuliaが定義時に拒否するので、分類できない宣言として扱う。

## メソッドの衝突判定

### 既定値とvarargsの衝突key

導入するメソッドには位置引数の既定値とvarargsを使える。既定値のある引数を含むメソッドは、Juliaが定義するarityごとに1つの衝突keyを持つ。例えば `f(x::Foo, y::Int = 1)` は `f(x::Foo)` と `f(x::Foo, y::Int)` のkeyを持つ。短いarityで使われないwhere変数は、Juliaと同じくkeyから除く。varargsは `Vararg` のkeyとして扱い、受け付けるarityのどれかで各位置の構文が一致するメソッドと衝突する。例えば `f(x::Foo, ys::Int...)` は、`f(x::Foo)`、`f(x::Foo, y::Int)`、`f(x::Foo, ys::String...)` と衝突する。`f(x::Foo, y::String)` とは衝突しない。空のtailのarityでは、tailだけが使うwhere変数をkeyから除くため、`f(x::Foo, ys::T...) where {T}` も `f(x::Foo)` と衝突する。`ys::Vararg{Int}` は `ys::Int...` と同じに扱う。個数をliteralの非負の `Int` で指定した最後の引数 `ys::Vararg{Int, 2}` は、同じ型の引数を2個並べた `y1::Int, y2::Int` と同じkeyになり、導入するメソッドの構文は `Vararg{Int, 2}` のまま残る。例えば `f(x::Foo, ys::Vararg{Int, 2})` は `f(x::Foo, a::Int, b::Int)` と `f(x::Foo, ys::Int...)` と衝突する。`Vararg{T, 0}` は引数を足さず、`T` だけを使うwhere変数はJuliaと同じくkeyから除く。大きな個数でも位置の数だけのkeyは作らない。whereで束縛した個数の `Vararg{Int, N} where {N}`、`Int` 以外のliteralや式の個数、既定値を持つ固定の個数、後ろにほかの位置引数が続く固定の個数は拒否する。可変長とみなすのは、`...`、whereで束縛していない `Vararg`、`Core.Vararg`、`Base.Vararg` だけで、`M.Vararg{Int}` などほかの修飾した名前は普通の型名として扱う。型注釈を省いた引数は、whereで束縛していない `Any` を注釈した引数と同じkeyになる。`where {Any}` で束縛した `Any` はwhere変数として扱う。選択型の注釈は必須の位置引数に付ける。必須の位置引数はすべてのarityに残るためである。keyword引数はJuliaのmethod dispatchに使われないため衝突keyに含まれない。返り値の型注釈はdispatch keyに含まれない。

### 検査の範囲

衝突検査はソース上の有限な構文keyを比較する。keyは構文上のmodule path、generic名、位置引数型、正規化したwhere変数と境界から作られる。callable objectのメソッドのkeyは、generic名の代わりに受け手の型の構文を含み、受け手の変数の名前を含まない。そのため、Juliaと同じく `(self::Scale)(x::Int)` と `(obj::Scale)(y::Int)` は同じメソッドとして衝突する。受け手の型に現れるwhere変数も、位置引数の型に現れるものと同じく保持し正規化する。たとえば `(s::Box{T})(x::T) where {T}` は `(o::Box{U})(y::U) where {U}` と衝突し、`(s::Box{Int})(x::Int)` とは衝突しない。元のソースの分解した引数 `(a, b)::Tuple{Int, Int}` は型注釈で、注釈がなければ `Any` でkeyを作る。導入するメソッドには分解した引数を使えない。読み取れないsource signatureを衝突なしとは扱わない。たとえば `f(x::Foo, ys::Vararg{Int, N}) where {N}` が元のソースにあれば、同じ関数への導入を `ArgumentError` で拒否する。[`include_weaved`](source-api.md)で、導入を行った式より後の式にその関数の読めないメソッドがある場合も同じである。元のソースの読み取れないメソッドがcallable objectのものなら、受け手の型の名前が同じcallable objectのメソッドの導入を拒否する。ほかの関数への導入は拒否しない。この検査はJuliaのdispatch意味論を解決しないため、別名、import alias、既存runtime method table、意味的な曖昧性は保証範囲外である。たとえば `Int` と `Integer` は別の構文なので、`f(x::Foo, ys::Integer...)` と `f(x::Foo, y::Int)` は衝突として扱わない。`@generated` で包んだ定義と、最上位の `if`・`@static if` の分岐の中の定義も読む。最上位やmodule直下の `global f(x::Foo) = ...` と `global function f(x::Foo) ... end` も、同じmoduleの通常のメソッド定義として検査する。`@eval` や他のmacroの中の定義と、`let` の中の `global` の定義は読めず、衝突の検査の対象にならない。

### where変数の正規化

where変数は、引数の型の中で最初に使う順に番号を付けてkeyにする。宣言の順やwhere変数の名前だけが違うメソッドは同じkeyになり、衝突する。たとえば `f(x::Box{T}, y::Vector{S}) where {S, T}` は `where {T, S}` の同じsignatureと衝突する。先に宣言したwhere変数を境界に書く `S <: T` は `T >: S` と同じ関係として扱うので、`f(x::Box{T}, y::S) where {T, S <: T}` は `where {S, T >: S}` の同じsignatureと衝突する。このkeyはwhereの構文から作る正準形なので、Juliaが型の意味だけで等しいとみなす形のすべてを同じkeyにはしない。正準形が一つに決まらない形では宣言の順のkeyを使うので、書き方を替えた同じメソッドを衝突として拒否しない。境界の端のwhere変数が引数の型に2回以上現れる形（`ys::S...` のvarargも2回と数える）、引数の型に現れず境界にだけ現れるwhere変数、正準形を作れない境界の連鎖や分岐がこれに当たる。たとえば `f(b::Box, x::T, y::S, z::S) where {T, S <: T}` と `where {S, T >: S}`、`f(b::Box, x::B, a::A, c::C) where {A, B <: A, C <: A}` と `where {B, C, A >: B}` は、Juliaでは同じメソッドを定義するが、衝突として検出しない。

### 同じ名前のmodule宣言

同じ名前のmodule宣言が同じ位置に複数あれば、衝突の検査は宣言ごとに分ける。Juliaは2つ目の宣言を評価すると、同じ名前のmoduleを新しいmoduleに置き換えるからである。それぞれの宣言のメソッドは別のgeneric functionに属する。たとえば `module M; struct Box end; end` を2回書き、両方の `Box` に `label(::Box) = 1` を導入できる。1つ目の宣言の元のソースに `label(::Box)` があっても、2つ目の宣言への導入は拒否しない。宣言は出現の位置で区別する。同じ構文のobjectを2か所に置いた場合も、2つの宣言になる。[`include_weaved`](source-api.md)では、別の式に書いた宣言も同じく区別し、先読みと逐次の検査にも同じ区別を使う。同じ宣言の中で重なる導入は拒否する。宣言を区別するのは衝突の検査だけである。`WithinModule` などの名前による選択と、生成関数に渡す `modulepath` は、構文上のmodule pathのままである。なお、Juliaはprecompile中のmoduleの置き換えを拒否する。同じstructを同じmoduleに2度宣言した入力では、2つ目の宣言への導入が1つ目の宣言のconstructorと衝突し、拒否する。

### 衝突のエラーの読み方

衝突の `ArgumentError` は、1行目に衝突の種類と、検査したメソッドのkeyを示す。2行目以降は、重なった理由を説明する。`overlapping positional arguments` は、両方のメソッドが作る位置引数の数（arity）である。`existing declaration` は先に記録した宣言で、元のソースのメソッド、先に処理したIntroductionのメソッド、`@kwdef` のkeyword constructor `Foo(; kwargs...)` のいずれかを示す。`new declaration` は検査したメソッドの宣言である。各宣言の下の行は、そのarityについて次のことを示す。`compared argument types` は比べた位置引数の型の構文で、注釈を省いた引数は `Any` と書く。同じ型が65個以上続く位置は `Vararg{Int, 100}` のようにまとめて書く。`not compared` は比べなかった部分で、渡さない既定値の引数、空のvarargのtail、keyword引数がある。`where variables not needed at this arity` は、そのarityで使わないためkeyから除いたwhere変数である。どちらの行も、該当するものがなければ出力しない。たとえば元のソースの `get(x::Foo) = 0` に `get(x::Foo, ys::T...) where {T} = ys` を導入すると、次のエラーになる（括弧内の位置は呼出しによって変わる）。

```text
ArgumentError: Introduction registration 1 (none:9) for Foo: Introduction: method collides with supported source signature ((:generic, (:get,)), ((:unbounded,),), ((:name, :Foo), (:vararg, (:variable, 1))))
overlapping positional arguments: 1
existing declaration: get(x::Foo)
  compared argument types: (Foo)
new declaration: get(x::Foo, ys::T...) where T
  compared argument types: (Foo)
  not compared: empty vararg tail ys::T...
  where variables not needed at this arity: T
```

この説明は衝突の判定を変えない。fieldの導入で生じる自動constructorを元のソースのconstructorが置き換える場合のエラー（`which a source constructor replaces`）は、この説明を含まない。

## constructorの保護

constructorの保護として、inner constructorが定義されていないstructでは、field数（導入したfieldを含む）と同じarityを作る `Foo` または `Foo{T}` constructorの導入を拒否する。既定値やvarargsで作るarityも対象になる。inner constructorがある場合は、構文として認識できる既存signatureと照合する。fieldを持つ `Base.@kwdef` のstructでは、inner constructorの有無によらず、位置引数を受け取らない `Foo()` の導入も拒否する。`@kwdef` が定義するkeyword constructor `Foo(; ...)` の `Foo()` を置き換えるためである。既定値やvarargsで作る位置引数なしのarityも対象になる。module pathで修飾した `M.Foo()` も同じである。parametricなstruct `Foo{T <: Real}` では、`@kwdef` が定義する `Foo{T}(; ...) where {T <: Real}` と同じ構文の `Foo{T}() where {T <: Real}` も拒否する。境界の異なる `Foo{T}() where {T <: Integer}` は別のメソッドなので拒否しない。fieldのない `@kwdef` structでも、fieldを導入した場合は同じく拒否する。constructor宣言を分類できない場合は、constructorとfieldの導入を拒否するが、通常メソッドの導入は可能である。

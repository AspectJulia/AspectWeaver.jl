# Introduction

[English](../en/introductions.md)

`Introduction` は、structを選ぶPointcutで選択したstructに、通常のメソッド、outer constructor、親型、既定値付きのfieldを追加する。既存のDataTypeは変更せず、`weave` が返すASTの宣言を変える。AST変換のため、導入したメソッドが実行可能になるのは返されたコードを通常どおり評価した後である。

## 最小例

generatorは `IntroductionTarget` を受け取り、メソッド宣言の `Expr`、宣言のVector、または複数宣言を含む `:block` / `:toplevel` を返す。次の例では、`Foo` に通常メソッドと、field数とは異なるarityのouter constructorを導入する。

```julia
using AspectWeaver

additions = Introduction(@PointcutStruct(:Foo), target -> [
    :(twice(x::Foo) = Foo(2 * x.value)),
    :(Foo(value::Integer, label::AbstractString) = Foo(value)),
])

output = weave(quote
    struct Foo
        value::Int
    end
    twice(Foo(3))
end; introductions=[additions])
result = Core.eval(Module(:Example), output)
@assert result.value == 6
```

## generatorが受け取る情報

`Introduction(pointcut, generator)` で、対象のPointcutと宣言を作るcallableを指定する。generatorには関数、クロージャ、callable structを使える。

pointcutには `@PointcutStruct`、`PC(:struct; ...)`、それらへ条件を追加した `FilteredPointcut`、またはstructだけを選ぶと判定できる合成Pointcutを渡す。和集合では両側、積集合では少なくとも片側がstruct専用である必要がある。`PC(:struct) | PC(:struct; mutable=true)` はimmutableとmutableの両方を選ぶ。同じstructを複数の枝が選んでも、そのIntroductionのgeneratorは一度だけ呼ばれる。

Introductionは、Module・`begin`ブロック・トップレベルに直接置かれたstructへメソッドを追加する。`Base.@kwdef struct` も対象にできる。docstringを付けたstruct（`Base.@kwdef struct` を含む。parserが付ける形と `@doc`・`Base.@doc`・`Core.@doc` のどれでもよい）も対象にでき、導入後のstructにもdocstringが残る。導入したメソッドはdocstringを付けた定義の横に置かれる。docstringを付けたModuleの中のstructも、Moduleの中に直接置かれたstructとして扱う。`if` の中のように、他の構文に包まれたstructを選択した場合は、黙って省略せず `ArgumentError` にする。

たとえば `PC(:struct) & NamePrefix("Record") & WithinModule((:App,))` は、`App` 内の名前が `Record` で始まるimmutable structを選ぶ。範囲条件の意味は[Pointcutの条件合成](pointcuts.md#条件を組み合わせる)、括弧と選択順は[Pointcut同士の合成](pointcuts.md#Pointcut同士を組み合わせる)を参照。

次の例では、同じIntroductionで両種類のstructにメソッドを追加する。

```julia
using AspectWeaver

records = (PC(:struct) | PC(:struct; mutable=true)) & NamePrefix("Record")
labels = Introduction(records, target ->
    :(record_label(x::$(target.name)) = $(String(target.name))))
output = weave(quote
    struct RecordA end
    mutable struct RecordB end
    (record_label(RecordA()), record_label(RecordB()))
end; introductions=[labels])
@assert Core.eval(Module(gensym(:RecordExample)), output) == ("RecordA", "RecordB")
```

generatorは、選択したstructごとに一度、元ソース順で呼ばれる。引数の `IntroductionTarget` は次の情報を持つ。

| field | 内容 |
| :--- | :--- |
| `name` | struct名の `Symbol` |
| `typeexpr` | 宣言の型式のコピー。評価済みの型ではない |
| `modulepath` | 構文上の親Module名を並べた `Tuple{Vararg{Symbol}}`。実際のModule参照ではない |
| `originalstruct` | 元のstruct宣言の独立したコピー |

通常メソッドは、位置引数の少なくとも一つに選択型を注釈する。例えば `x::Foo`、`x::Foo{T}`、`x::Type{Foo}` の形を使う。parametricな型で `T` などのwhere変数が必要な場合、generatorが宣言に明示する。`probe(x::Box) where {Box}` のように選択型と同じ名前をwhereで束縛すると、その名前はwhere変数を指すため、選択型の注釈とみなさない。`where {Type}` と書いた `::Type{Box}` も同じである。

```julia
using AspectWeaver

unwrapper = Introduction(@PointcutStruct(:Box), target -> [
    :(unwrap(x::Box{T}) where {T} = x.value),
])

box_output = weave(quote
    struct Box{T}
        value::T
    end
    unwrap(Box(7))
end; introductions=[unwrapper])
@assert Core.eval(Module(:BoxExample), box_output) == 7
```

constructorのcalleeは選択型を指す。例えば `Foo(value::Integer, label::AbstractString) = ...` はouter constructorである。generic名には通常名と修飾名を使える。別Moduleのgenericへ追加するときは `Base.show(...)` のように明示修飾する。

callable object（Juliaのfunction-like object）のメソッドも導入できる。calleeに受け手（receiver）を `(self::Foo)` または `(::Foo)` と書き、受け手の型を選択型にする。parametricな型では `(self::Box{T})(x::T) where {T}` のように型引数を書け、module pathで修飾した `M.Foo` も使える。受け手の型が選択型なら、位置引数に選択型を注釈しなくてよい。受け手が別の型のものと、選択型と同じ名前をwhereで束縛したものは拒否する。`(::Type{Foo})(...)` もconstructorを定義するため拒否する。callable objectのメソッドはconstructorではないので、constructorの保護の対象にならない。例えばfieldを1個持つ `Foo` に `(self::Foo)(x)` を導入でき、`Base.@kwdef` のstructに引数のない `(self::Config)()` を導入できる。

```julia
using AspectWeaver

scale = Introduction(@PointcutStruct(:Scale), target -> [
    :((self::Scale)(x::Number) = self.factor * x),
    :((::Scale)(x::AbstractString) = repeat(x, 2)),
])
output = weave(quote
    struct Scale
        factor::Int
    end
    (Scale(3)(2), Scale(3)("ab"))
end; introductions=[scale])
@assert Core.eval(Module(gensym(:CallableExample)), output) == (6, "abab")
```

## 登録と変換

`weave` に直接渡す場合は `introductions` keywordを指定する。登録APIでも同じ配列を保持させられる。

`Introduction{F}` はgeneratorの具体型を保持するため、`[intro]` で作った配列の要素型もそのgenerator型に特殊化する。登録後に別のgenerator型のIntroductionへ要素を置き換えたり追加したりする場合は、`Introduction[intro]` または `Introduction[]` で異なる型を収められる配列を作る。`setupasp` は渡された配列を保持し、要素の置換も後続の変換へ反映する。

```julia
using AspectWeaver

item_intro = Introduction(@PointcutStruct(:Item), target -> [
    :(label(x::Item) = x.value),
])
setupasp(Aspect[]; scope=@__MODULE__, introductions=[item_intro])
item_output = asp_code_nr(quote
    struct Item
        value::Int
    end
    label(Item(8))
end)
@assert Core.eval(@__MODULE__, item_output) == 8
```

`setupasp` が登録したすべての変換にIntroductionの適用が含まれる。`introductions` の既定値は空配列である。

generatorの返却値はメソッド宣言と `IntroducedSupertype`／`IntroducedField` に限られ、引用式や `:inert` の中へ隔離した宣言は導入されない。導入後の宣言は元のstructの位置に置かれ、通常のweavingを受けるため、既存のAdviceも適用される。

`preserve_module=true` の場合、出力には元のsource moduleを導入なしで保持し、導入を含む変換済みのmoduleを改名して配置する。追加メソッドが入るのは変換済みmoduleであり、元のmoduleではない。

## 親型とfieldの導入

generatorは、メソッド宣言と一緒に `IntroducedSupertype` と `IntroducedField` を返せる。

```julia
using AspectWeaver

shape = Introduction(@PointcutStruct(:Circle), target -> [
    IntroducedSupertype(:Shape),
    :(sides(::Circle) = 0),
])
counter = Introduction(@PointcutStruct(:Config), target -> [
    IntroducedField(:(hits::Int = 0)),
])
code = quote
    abstract type Shape end
    struct Circle
        r::Float64
    end
    Base.@kwdef struct Config
        name::String = "default"
    end
    (Circle(1.0) isa Shape, sides(Circle(1.0)), Config(name = "a").hits)
end
output = weave(code; introductions=[shape, counter])
@assert Core.eval(Module(gensym(:TypeIntroductionExample)), output) == (true, 0, 0)
```

| 値 | 条件 |
| :--- | :--- |
| `IntroducedSupertype(expr)` | 元のstructが親型を宣言していないこと。1つのstructに導入できる親型は1つで、複数の登録が指定すると衝突として拒否する。`expr` は名前、`A.B`、`T{...}` の構文に限り、変換時には評価しない。抽象型でなければ、struct定義の評価時にJuliaのエラーになる |
| `IntroducedField(:(name::T = default))` | 既定値は必須で、名前が既存のfieldや他の導入と重なれば拒否する。fieldは本体の末尾に加わる。対象のstructとconstructorの扱いは次の表のとおり |

| 対象のstruct | 導入後のconstructor |
| :--- | :--- |
| inner constructorを持たないstruct（`Base.@kwdef` の有無を問わない） | 自動定義の位置引数constructorは、導入したfieldの数だけ引数が増える。加えて、元のfield数の位置引数を受け取り、既定値を補うouter constructorを定義する |
| inner constructorを持つstruct（`Base.@kwdef` で包まないもの） | inner constructorは変更しない。本体の `new(...)` 呼出しの末尾に既定値を補う |

```julia
using AspectWeaver

width = Introduction(@PointcutStruct(:Span) | @PointcutStruct(:Checked), target -> [
    IntroducedField(:(width::Int = hi - lo)),
])
output = weave(quote
    struct Span
        lo::Int
        hi::Int
    end
    struct Checked
        lo::Int
        hi::Int
        Checked(lo, hi) = lo <= hi ? new(lo, hi) : new(hi, lo)
    end
    (Span(2, 5).width, Span(2, 5, 0).width, Checked(5, 2).width)
end; introductions=[width])
@assert Core.eval(Module(gensym(:FieldExample)), output) == (3, 0, 3)
```

`Span(2, 5)` は元のfield数のconstructorを通り、既定値 `hi - lo` を補う。`Span(2, 5, 0)` は導入したfieldを明示する。`Checked(5, 2)` は `new(hi, lo)` を通る。既定値の `hi` と `lo` はfieldの値（5と2）を指すので、`width` は3になる。

fieldを導入した `Base.@kwdef` structでは、keyword constructor（`Config(name = "a")`）の呼出しもそのまま動く。

constructorの定義、inner constructorを持つstructの条件、既定値の評価順の詳しい規則は[fieldの導入とconstructor](introduction-constraints.md#fieldの導入とconstructor)を参照する。

## 制約と衝突判定

衝突や不整合を検出した導入は、変換時に `ArgumentError` で拒否する。主な制約は次のとおりである。

- 導入するメソッドが、元のソースや他の導入のメソッドと同じsignatureを持つ場合は拒否する。比べるのは構文で、別名やimportは解決しない（[メソッドの衝突判定](introduction-constraints.md#メソッドの衝突判定)）。
- inner constructorを持たないstructには、fieldの数と同じ個数の位置引数を取るconstructorを導入できない（[constructorの保護](introduction-constraints.md#constructorの保護)）。
- inner constructorを持つstructにfieldを導入できるのは、`new(...)` の引数の数が元のfieldの数と一致する場合である（[inner constructorを持つstruct](introduction-constraints.md#inner-constructorを持つstruct)）。
- `if` の中など、他の構文に包まれたstructは対象にできない。

Introductionが作り直したmoduleとstructは、`@attr` のタグを保つ。そのため、`Tagged` や、タグ付きのmoduleを指す `Within` での選択は、Introductionを加えても変わらない。

inner constructor、既存DataTypeの変更、型引数の追加、一般的なinterface導入は提供しない。

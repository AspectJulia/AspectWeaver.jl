# Introduction

[日本語](../ja/introductions.md)

`Introduction` adds ordinary methods, outer constructors, a supertype and fields with defaults to structs selected by a Pointcut that selects structs. It does not change existing DataTypes; it changes the declarations in the AST returned by `weave`. Because this is an AST transformation, introduced methods become executable only after the returned code is evaluated as usual.

## Minimal example

The generator receives an `IntroductionTarget` and returns an `Expr` of a method declaration, a Vector of declarations, or a `:block` / `:toplevel` containing multiple declarations. In the following example, an ordinary method and an outer constructor with an arity different from the number of fields are introduced into `Foo`.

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

## Information the generator receives

`Introduction(pointcut, generator)` specifies the target Pointcut and the callable that creates the declarations. The generator can be a function, a closure or a callable struct.

As the Pointcut, pass `@PointcutStruct`, `PC(:struct; ...)`, a `FilteredPointcut` that adds conditions to them, or a composite Pointcut that can be determined to select only structs. For a union, both sides, and for an intersection, at least one side must be struct-only. `PC(:struct) | PC(:struct; mutable=true)` selects both immutable and mutable structs. Even if multiple branches select the same struct, the generator of that Introduction is called only once.

An Introduction adds methods to structs placed directly in a Module, a `begin` block or the top level. A `Base.@kwdef struct` can also be selected. A struct with a docstring (including a `Base.@kwdef struct`; the form the parser attaches and `@doc`, `Base.@doc` and `Core.@doc` are all accepted) can also be selected, and the struct keeps its docstring after the introduction. Introduced methods are placed next to the documented definition. A struct inside a Module with a docstring is treated as a struct placed directly in that Module. If a struct wrapped in other syntax is selected, such as inside an `if`, it is not silently skipped; it raises an `ArgumentError`.

For example, `PC(:struct) & NamePrefix("Record") & WithinModule((:App,))` selects immutable structs in `App` whose names start with `Record`. For the meaning of scope conditions, see [Combining Pointcut conditions](pointcuts.md#Combining-conditions); for parentheses and selection order, see [Combining Pointcuts](pointcuts.md#Combining-Pointcuts).

The following example adds a method to both kinds of struct with the same Introduction.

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

The generator is called once for each selected struct, in original source order. The `IntroductionTarget` argument has the following information.

| field | Contents |
| :--- | :--- |
| `name` | `Symbol` of the struct name |
| `typeexpr` | Copy of the type expression of the declaration; not an evaluated type |
| `modulepath` | `Tuple{Vararg{Symbol}}` of the syntactic parent Module names; not actual Module references |
| `originalstruct` | Independent copy of the original struct declaration |

An ordinary method annotates at least one positional argument with the selected type, using forms such as `x::Foo`, `x::Foo{T}` or `x::Type{Foo}`. When a parametric type needs where variables such as `T`, the generator states them explicitly in the declaration. When a where clause binds the name of the selected type, as in `probe(x::Box) where {Box}`, the name refers to the where variable and does not count as an annotation with the selected type. The same holds for `::Type{Box}` written with `where {Type}`.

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

The callee of a constructor refers to the selected type. For example, `Foo(value::Integer, label::AbstractString) = ...` is an outer constructor. Both plain and qualified names can be used for the generic name. When adding to a generic in another Module, qualify it explicitly, as in `Base.show(...)`.

Methods of callable objects (Julia's function-like objects) can be introduced too. Write the receiver as the callee, `(self::Foo)` or `(::Foo)`, with the selected type as the receiver's type. For a parametric type, type arguments can be written, as in `(self::Box{T})(x::T) where {T}`, and `M.Foo` qualified with the module path can be used. When the receiver has the selected type, no positional argument needs to be annotated with it. A receiver of another type, and one whose type is a where binder named like the selected type, are rejected. `(::Type{Foo})(...)` is also rejected, as it defines a constructor. Methods of callable objects are not constructors, so constructor protection does not apply to them. For example, `(self::Foo)(x)` can be introduced into a `Foo` with one field, and `(self::Config)()` without arguments into a `Base.@kwdef` struct.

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

## Registration and transformation

When passing directly to `weave`, specify the `introductions` keyword. The registration API can also hold the same array.

Because `Introduction{F}` keeps the concrete type of the generator, the element type of an array created with `[intro]` is also specialized to that generator type. If you will replace elements with, or add, Introductions of a different generator type after registration, create an array that can hold different types with `Introduction[intro]` or `Introduction[]`. `setupasp` keeps the array it is given, and element replacements are also reflected in subsequent transformations.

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

The introductions are included in every transformation registered by `setupasp`. The default value of `introductions` is an empty array.

The generator's return values are limited to method declarations and `IntroducedSupertype`/`IntroducedField`, and declarations isolated inside quoted expressions or `:inert` are not introduced. Introduced declarations are placed at the position of the original struct and undergo ordinary weaving, so existing Advice is applied to them too.

With `preserve_module=true`, the output keeps the original source module without the introductions, and places the transformed module containing the introductions under a new name. The added methods go into the transformed module, not the original module.

## Introducing supertypes and fields

Besides method declarations, a generator can return `IntroducedSupertype` and `IntroducedField` values.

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

| Value | Conditions |
| :--- | :--- |
| `IntroducedSupertype(expr)` | The original struct declares no supertype. A struct can receive one supertype; several registrations specifying one are rejected as a collision. `expr` is limited to a name, `A.B` or `T{...}` syntax and is not evaluated during transformation. If it is not an abstract type, Julia raises an error when the struct definition is evaluated |
| `IntroducedField(:(name::T = default))` | A default is required, and a name that duplicates an existing or introduced field is rejected. The field is appended to the end of the body. The supported structs and the effect on constructors are listed in the next table |

| Selected struct | Constructors after the introduction |
| :--- | :--- |
| A struct without inner constructors (with or without `Base.@kwdef`) | The automatic positional constructors gain one argument per introduced field. In addition, outer constructors that take the original number of positional arguments fill the defaults |
| A struct with inner constructors (not wrapped by `Base.@kwdef`) | The inner constructors are kept. The defaults are appended to each `new(...)` call in their bodies |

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

`Span(2, 5)` goes through the original-arity constructor, which fills the default `hi - lo`. `Span(2, 5, 0)` passes the introduced field explicitly. `Checked(5, 2)` goes through `new(hi, lo)`. The `hi` and `lo` in the default refer to the field values (5 and 2), so `width` is 3.

For a `Base.@kwdef` struct with an introduced field, keyword construction (`Config(name = "a")`) also keeps working.

For the detailed rules on the constructors that are defined, the conditions for structs with an inner constructor and the evaluation order of default values, see [Field introduction and constructors](introduction-constraints.md#Field-introduction-and-constructors).

## Constraints and conflict detection

An introduction in which a collision or an inconsistency is detected is rejected with an `ArgumentError` at transformation time. The main constraints are as follows.

- An introduced method that has the same signature as a method of the original source or of another introduction is rejected. The comparison is syntactic, and aliases and imports are not resolved ([Method collision checks](introduction-constraints.md#Method-collision-checks)).
- A constructor that takes as many positional arguments as the struct has fields cannot be introduced to a struct without an inner constructor ([Constructor protection](introduction-constraints.md#Constructor-protection)).
- A field can be introduced to a struct with an inner constructor only when the number of arguments of `new(...)` equals the original number of fields ([Structs with an inner constructor](introduction-constraints.md#Structs-with-an-inner-constructor)).
- A struct wrapped in other syntax, such as inside an `if`, cannot be a target.

Modules and structs rebuilt by an introduction keep their `@attr` tags. Selection with `Tagged`, or with `Within` a tagged module, therefore does not change when introductions are added.

It does not provide inner constructors, changes to existing DataTypes, added type parameters, or general interface introduction.

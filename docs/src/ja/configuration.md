# 設定と例外

[English](../en/configuration.md)

`AspConfig` は織込みの設定をまとめた値である。keywordで項目を指定して作り、`weave`、`@weave`、`setupasp` の `config` に渡す。

```julia
using AspectWeaver

code = quote
    work(x) = x + 1
    work(1)
end
aspects = [Aspect(@PointcutExecutionFunction(:work), @AdviceBefore(jp -> :(() -> nothing)))]
config = AspConfig(strict = false, preserve_linenumbernodes = true)
output = weave(code, aspects; config)
@assert Core.eval(Module(gensym(:Configured)), output) == 2
```

| 項目 | 既定値 | 内容 |
| :--- | :--- | :--- |
| `strict` | `true` | 未対応の構文へのAdviceを `ArgumentError` にする。`false` では、その箇所のAdviceを省いて診断を残す（[変換結果の診断](diagnostics.md)）。`weave` の `strict` keywordでも指定できる |
| `preserve_linenumbernodes` | `false` | `true` では、出力のASTに入力の行番号（`LineNumberNode`）を残す。`false` では取り除く |
| `expand_dot_macro` | `false` | `true` では、選択の前にBaseの `@.` を展開し、その内側を選べるようにする |
| `debug_print_generated_syntax_tree` | `false` | `true` では、生成したコードの全文をログに出力する |
| `toolsetname_header` | `:asp` | `setupasp` が登録する関数とマクロの名前の接頭辞。`:asp` では `asp_code`・`asp_src`・`asp_code_nr`・`asp_src_nr` と `@asp`・`@asp_nr` を登録する |
| `preserve_module` | `false` | `true` では、入力のmoduleを元のまま残し、織り込んだmoduleを改名して並べて出力する |
| `newname_prefix`、`newname_suffix` | `nothing` | `preserve_module=true` で、織り込んだmoduleの名前の前後に付けるSymbol |

`call_scope`、`precedence`、`introductions` は `AspConfig` の項目ではなく、`weave` などのkeywordで指定する（[`weave` でASTだけを得る](weave.md#weave-でASTだけを得る)）。

## 各項目の補足

`AspConfig()` は生成コード全文を出力しない。調査時は `debug_print_generated_syntax_tree=true` を指定する。AspectWeaverの読込は利用者のglobal loggerを変更しない。ログの保存先と表示水準は呼出側のLogging設定に従う。

`expand_dot_macro=true` は索引を作る前にBaseの `@.` を展開し、その内部を選べるようにする。既定は `false`。詳細は[broadcastの選択とAdvice](pointcuts.md#broadcastの選択とAdvice)を参照。

保存した織込み結果を表示する場合は[生成ASTの表示](debugging.md#生成ASTの表示)、登録した設定の確認・filter・並べ替えは[設定の確認と変更](aspect-configuration.md#設定の確認と変更)を参照。

`preserve_module=true` には、空でない `newname_prefix` または `newname_suffix` が必要である。両方が `nothing` または空Symbolなら、`setupasp` はツール関数を登録する前に `ArgumentError` を返す。

改名は各Moduleの宣言の名前だけを変える。Moduleの中で元の名前で自分を参照する式（`module A ... A.x ... end` の `A.x`）は改名されないため、改名後のModuleでは `A` が未定義になる。改名後の名前が同じ入力の別の最上位Moduleの名前と重なる場合、`weave` は `ArgumentError` を返す。

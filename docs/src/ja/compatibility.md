# 対応環境と検証

[English](../en/compatibility.md)

最小対応系列はJulia 1.10で、1.10以降の1.xに対応する。Loggingは付属標準ライブラリの1.x、EzXMLは1.2以上の1.xを使う。ルートと文書環境の `Project.toml` は `julia = "1.10"` を指定する。

callのWithArgs／Aroundで評価を伴う引数を扱える版は、これより狭いJulia 1.10系と1.11〜1.14系である。1.15以降など未確認の版では `ArgumentError` にする。詳しくは[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)を参照する。

機能ごとの対応版は次のとおりである。

| 機能 | 対応するJulia |
| :--- | :--- |
| パッケージ全体 | 1.10以降の1.x |
| callのWithArgs／Aroundで、評価を伴う引数を扱う | 1.10系と1.11〜1.14系。未確認の版では `ArgumentError`（[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)） |
| `CFlow`／`CFlowBelow` の `propagate_tasks=true` | 1.11以降。1.10では `ArgumentError`（[実行時の条件](pointcuts.md#実行時の条件)） |
| `for` を重ねたgeneratorの外側と、型付きの内包表記のgeneratorへのAdvice | 1.10〜1.13で確認。loweringが異なる版では `ArgumentError`（[`Pointcut` factory](pointcuts.md#Pointcut-factory)） |
| `call_scope=:fragment` でのWithArgsの更新代入 | 1.10では、演算子を読む時点がJuliaと異なる場合がある（[参照と代入](references.md)） |

CIの構成と、各版で全テストを実行する手順は[開発ガイド](development.md#対応版の確認)にある。

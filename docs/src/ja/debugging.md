# 選択と生成コードの調査

[English](../en/debugging.md)

織込みの結果が想定と違うときや、Adviceを付ける前に対象を確かめるときに使うAPIをまとめる。知りたいことから、使うAPIを選ぶ。各コードブロックは単独で実行できる。

| 知りたいこと | API | 参照先 |
| :--- | :--- | :--- |
| Pointcutがどの位置を選ぶか | `select_joinpoints` | [選択と前後比較](#選択と前後比較) |
| 織込みの前後でASTがどう変わるか | `preview_weave`、`render_preview` | [選択と前後比較](#選択と前後比較)、[生成ASTの表示](#生成ASTの表示) |
| ある位置が選ばれる理由、選ばれない理由 | `explain_selection` | [選ばれる理由・選ばれない理由を調べる](#選ばれる理由・選ばれない理由を調べる) |
| 織込みで動作が変わっていないか | `compare_woven`、`assert_woven_matches` | [元のコードと織込み後のコードの動作を比べる](#元のコードと織込み後のコードの動作を比べる) |
| 選びたい式に合うPointcutの候補 | `suggest_pointcuts` | [印を付けた式からPointcut候補を得る](suggestions.md) |
| 結果をCIやエディタで扱う値にする | `report_data`、`report_json` | [CIやエディタ向けのデータに変換する](report-data.md) |
| 登録したAspectの列と設定 | `inspect_aspects` | [設定の確認と変更](aspect-configuration.md) |
| 未対応の構文でどの工程が失敗するか | `inspect_support` | [部分対応の検査と準備済み入力の再利用](inspection.md) |

これらのAPIは `using AspectWeaver` で使える。定義先の名前空間は[module構成](modules.md)を参照。調査用のAPIも入力の前処理やgeneratorを実行することがある。APIごとの違いは[調査APIが実行する処理](#調査APIが実行する処理)にある。

## 選択と前後比較

`identity` の呼出しを1か所選び、Before Adviceを織り込む例。

```julia
using AspectWeaver

input = :(identity(1))
pc = PC(:call_function; pattern=:identity)
selection = select_joinpoints(input, pc)
@assert length(selection.occurrences) == 1

aspect = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)); name=:trace)
records = WeaveDiagnostic[]
preview = preview_weave(input, [aspect]; sym_prefix=:example, diagnostics=records)
@assert preview.summary.selected_count == 1
@assert preview.summary.applied_count == 1
@assert preview.summary.issue_count == 0
@assert summarize_diagnostics(records) == preview.summary
println(render_preview(preview))
```

```text
Changed; generators ran during preview; program bodies were not evaluated.
selection_scope=static_candidates; runtime_validation=not_run
Per-aspect occurrences: selected=1, applied=1, issues=0
aspect 1 (registration 1), occurrence 1 call /call[@name='identity'][@argc='1'] at unknown source:? position (1,); runtime_guarded=false; plan=planned
Before introductions (AST display):
$(Expr(:toplevel, :(identity(1))))
Generated (AST display):
$(Expr(:toplevel, :(((()->begin
          $(Expr(:meta, :inline))
          nothing
      end))()), :(identity(1))))
```

`select_joinpoints` は `Pointcut` を受け取る。保存した文字列を使う場合は、先に `parse_pointcut(text)` で読み戻す。includeの基準は `dir`（既定は `pwd()`）で指定する。

`selection.occurrences` の各要素には次の情報がある。

| 項目 | 読み方 |
| :--- | :--- |
| `id` | 1回の構造index内でoccurrenceを識別する番号。別の呼出し間の安定IDとして使わない |
| `path` | XML構造を読むための表示用パス。一意なXPathではない |
| `kind` / `expression_type` | XML要素の種類／対応する構文の分類型 |
| `location.position` | `selection.selection_input` 内の子番号tuple。内部メタデータを除いて辿る |
| `location.file` / `location.line` | 元のファイルと行。情報がない場合は `nothing` |

XML上の別occurrenceが同じAST位置に対応する場合も、それぞれ結果に残る。`path` や `position` で重複を除くと、選択件数を失う。

`preview_weave` は実際のweaveを1回行い、次の段階を保存する。

| 項目 | 保存するAST・結果 |
| :--- | :--- |
| `rawinput` | 呼出しに渡した元ASTのコピー |
| `before` | 正規化済み、Introduction適用前のAST |
| `selection_input` | Introduction適用後、Advice適用前のAST。preview内の選択位置の参照先 |
| `after` | 実際の織込み結果 |
| `selections` | Aspectごとの選択結果。`aspect_index`、元の列での `registration_index`、`occurrences` を持つ |
| `plans` | Aspectが選んだoccurrenceごとの適用の予定（`OccurrencePlan`）。weaveの順に並ぶ |
| `cflow_entries` | `CFlow`・`CFlowBelow` の入口に加える処理の一覧（`CFlowEntryPlan`） |
| `introduction_constructors` | Introductionが選んだstructの後に置く予定のconstructorの一覧（`IntroductionConstructorPlan`）。置く順に並ぶ |

`preview.changed` は、`before` と `after` のAST全体を1回だけ比べた結果である。Aspectや選択ごとには比べず、`before` はIntroduction適用前なので、Introductionによる変更も含む。元コードのテキスト差分を表す値ではない。

比較は同一性でなく構造の等価で、Exprの `head` と引数を順に比べる。`:block`・`:quote` の引数と最上位の引数にある行番号メタデータ（`LineNumberNode` と `:line` 式）は除き、`macrocall` の引数など他の位置の `LineNumberNode` は比べる。Symbolは名前で比べ、gensymや変数名の付け替えを同じとみなさないので、Adviceがgensymを入れれば `true` になる。`QuoteNode` は内容で比べ、引用した式は行番号メタデータも含めて比べる。Exprと `QuoteNode` 以外の値は、Juliaの版によらず、型が同じで `isequal` が真のときに等しいとみなす。そのため、リテラル `1` を `1.0` に置き換えると `true` になる。ASTに埋め込んだ配列などの可変値は、`before` がコピーを持っていても内容が同じなら等しいので、Aspectがなければ `false` である。

`changed` は適用件数とは別の値である。一致するAdviceがなければ `false` になる。本体が `nothing` だけのBefore Adviceも呼出しを織り込むので `true` になる。Rewriteが元の式またはそのコピーを返すと、文の位置では `false` になる。呼出しの引数などの位置ではweaveが置換結果を `begin` ブロックで包むので、同じ式を返しても `true` になる。

Introductionが生成したメソッドもAdviceの選択対象になり得るため、位置の調査には `before` でなく `selection_input` を使う。

previewの位置は `preview.selection_input` の中で辿る。Introductionがあると、`preview.selection_input` を `select_joinpoints` に渡して選び直した位置とは一致しないことがある。weaveはIntroductionの適用後も最上位の文の数を元のASTと同じに保つ。そのため、メソッドを導入した文は、元の文と導入した定義を並べた `begin` ブロック1つになり、`selection_input` の最上位の1要素として残る。そのブロックの値は最後に導入した定義の値（メソッドなら関数、constructorなら型）で、素のstruct文の `nothing` ではない。`include_weaved` や `@weave` の最後の式がその文なら、その値を返す。一方 `select_joinpoints` は準備で最上位の `begin` ブロックを展開するので、そのブロックの中と後ろの文の番号がずれる。どちらの位置も、それぞれの結果の `selection_input` の中では正しい。選び直した位置は、選び直した結果の `selection_input` で辿る。

```julia
using AspectWeaver

intro = Introduction(PC(:struct; pattern=:Widget),
    _ -> :(payload(x::Widget) = identity(x.value)))
pc = PC(:call_function; pattern=:identity)
aspect = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))
preview = preview_weave(:(struct Widget; value::Int; end), [aspect];
    introductions=[intro])
reselected = select_joinpoints(preview.selection_input, pc)
shown = only(only(preview.selections).occurrences).location.position
again = only(reselected.occurrences).location.position
@assert Meta.isexpr(only(preview.selection_input.args), :block)
@assert length(reselected.selection_input.args) == 2
println((shown, again))
```

```text
((1, 2, 2, 2), (2, 2, 2))
```

`preview.summary` は今回の `diagnostics` の要約で、`selected_count`、`applied_count`、`issue_count`、種類別件数の `kinds` を持つ。同じ場所を複数のAspectが選べば、その分を数える。`issue_count` はそれ以外の診断レコード数で、場所の重複除去数ではない。

`plans` の各要素は `aspect_index`、`registration_index`、`occurrence_id`、`status`、`diagnostic` を持つ。`occurrence_id` は `selections` のoccurrenceの `id` である。`status` は次のいずれかで、`diagnostic` は省いた理由を記した診断の `preview.diagnostics` での番号（理由の診断がなければ `nothing`）である。

| `status` | 意味 |
| :--- | :--- |
| `:planned` | そのAspectのAdviceを置く |
| `:skipped_unsupported` | そのoccurrenceはAdviceを受け付けないので省く。`diagnostic` は `unsupported` の診断を指す |
| `:skipped_inactive` | Adviceを持たないAspectが、マクロやgeneratorが構文の形を要求する位置を変えずに残す。診断はない |
| `:skipped_generated` | その `@generated` 関数へのAdviceが拒否され、その関数にはどのAdviceも置かない。`diagnostic` は拒否の診断を指す |

Aspectごとの `:planned` の数は、そのAspectの `matched`／`no_match` の診断の `applied_count` と等しく、`plans` の数は `selected_count` と等しい。`selected_count` と `applied_count` の意味は変わらない。

`cflow_entries` の各要素は、Aspectの `CFlow`・`CFlowBelow` 条件の入口1か所を表し、`aspect_index`、`registration_index`、`condition`（`:CFlow` または `:CFlowBelow`）、`propagate_tasks`（条件のTaskへの伝播の設定）、`entry`（入口のoccurrence。`location` にファイル・行・AST位置を持つ）、`status`（`:applied` または `:rejected`）、`diagnostic`（拒否の理由の診断の番号、または `nothing`）を持つ。入口はAdviceの選択と別に数え、`selected_count` と `applied_count` に含めない。

```julia
using AspectWeaver

input = Meta.parseall("entry() = target(1)\nidentity.([1])\ntarget(2)"; filename="app.jl")
target = PC(:call_function; pattern=:target)
before = @AdviceBefore(jp -> :(() -> nothing))
propagate = isdefined(Base, :ScopedValues)
aspects = [
    Aspect(target & CFlow(PC(:execution_function; pattern=:entry)), before),
    Aspect(target & CFlowBelow(PC(:call_function; pattern=:identity); propagate_tasks=propagate), before),
]
preview = preview_weave(input, aspects; strict=false, call_scope=:complete)
@assert all(plan -> plan.status === :planned, preview.plans)
applied, rejected = preview.cflow_entries
@assert applied.condition === :CFlow && applied.status === :applied
@assert applied.entry.location.line == 1
@assert rejected.condition === :CFlowBelow && rejected.propagate_tasks == propagate
@assert rejected.status === :rejected
println(preview.diagnostics[rejected.diagnostic].message)
```

```text
ArgumentError: Unsupported syntax at app.jl:2, AST position (4,): ArgumentError: Control-flow entries and dynamic guards do not support broadcast calls
```

`introduction_constructors` の各要素は、Introductionの検査を通ったconstructor 1つを表す。previewはIntroductionの計算を変えず、weaveが判定した結果を記録する。衝突が見つかれば、weaveと同じくpreviewも `ArgumentError` を送出し、一覧は返らない。generatorが返したconstructor以外のメソッドは一覧に含めない。元のフィールド数のconstructorは、内部constructorを持たないstructにフィールドを導入したときに作られる（[親型とfieldの導入](introductions.md#親型とfieldの導入)を参照）。各要素は次の項目を持つ。

| 項目 | 内容 |
| :--- | :--- |
| `registration_index` | `introductions` の中のIntroductionの番号。元のフィールド数のconstructorでは、最初にフィールドを導入したIntroductionの番号 |
| `target` | 対象のstructを含むModuleの経路と、structの名前のtuple（例: `(:M, :S)`） |
| `kind` | `:original_arity`（元のフィールド数の引数を受け取り、導入したフィールドの既定値を補うconstructor）または `:introduced`（generatorが返したconstructor） |
| `signature` | 生成する予定のsignatureの構文。`where` と戻り値の型注釈を含む。元のフィールド数のconstructorでは、ソースに書かれたフィールドの型を使う |
| `calls` | 元のフィールド数のconstructorが呼び出す、全フィールドを受け取るconstructorの呼出し（例: `:(S(x, y))`）。`:introduced` では `nothing` |
| `keys` | 衝突の判定で比べるキーの文字列。作られるメソッド1つにつき1つ |
| `guarded` | `true` のとき、出力する定義はstructの定義の後に評価し、フィールドの型や型引数の範囲を定義済みのstructから読む。そのため出力するASTは `signature` と同じではない |
| `status` | 次の表のいずれか |

| `status` | 意味 |
| :--- | :--- |
| `:planned` | 出力する。ソースのメソッドと、先に処理したIntroductionのメソッドとの衝突を検査済み |
| `:planned_unchecked` | フィールドの型の構文から衝突のキーを作れないので、検査せずに出力する。`keys` は空 |
| `:omitted_source` | 同じキーのソースのメソッドが自動のconstructorを置き換えているので、出力しない |

```julia
using AspectWeaver

source = quote
    struct Point
        x::Int
    end
    struct Label
        text
    end
    Label(text) = Label(text, :none)
end
fields = Introduction(PC(:struct), _ -> IntroducedField(:(tag::Symbol = :none)))
parse_point = Introduction(PC(:struct; pattern=:Point),
    _ -> :(Point(s::String) = Point(parse(Int, s))))
preview = preview_weave(source; introductions=[fields, parse_point])
untyped, typed, parsed, omitted = preview.introduction_constructors
@assert untyped.kind === :original_arity && untyped.calls == :(Point(x, tag))
@assert typed.signature == :(Point(x::Int)) && typed.guarded
@assert parsed.kind === :introduced && parsed.registration_index == 2
@assert omitted.target == (:Label,) && omitted.status === :omitted_source
text = render_preview(preview)
println(join(filter(startswith("introduction constructor"), split(text, '\n')), '\n'))
```

```text
introduction constructor (registration 1) for Point: original_arity Point(x); calls Point(x, tag); planned; guarded=false
introduction constructor (registration 1) for Point: original_arity Point(x::Int); calls Point(x, tag); planned; guarded=true
introduction constructor (registration 2) for Point: introduced Point(s::String); planned; guarded=false
introduction constructor (registration 1) for Label: original_arity Label(text); calls Label(text, tag); omitted_source; guarded=false
```

外部の `diagnostics` 配列には、成功時も失敗時も今回のレコードを1回だけ追記する。元からあるレコードは保持し、previewの要約には含めない。保存済み配列をまとめ直す場合は `summarize_diagnostics(records)` を使う。

### 保存する項目を減らす

`detail` keywordで、previewが作って保存する項目を選べる。既定は `:full` で、上の項目をすべて保存する。どのモードでもweaveは1回だけ行う。generatorの実行回数と順序、外部の `diagnostics` 配列への追記、`InspectionContext` のcacheを結果から切り離すことは、モードによって変わらない。

| `detail` | 保存する項目 | `nothing` になる項目 |
| :--- | :--- | :--- |
| `:full` | すべて | なし |
| `:generated` | `after`、`diagnostics`、`summary` | `rawinput`、`before`、`selection_input`、`selections`、`changed`、`plans`、`cflow_entries`、`introduction_constructors` |
| `:summary` | `diagnostics`、Aspect別の件数を加えた `summary` | `:generated` の項目と `after` |

`nothing` になる項目は作らない。元AST・Introduction前後のASTのコピー、occurrenceの一覧、`changed` の比較を省くので、時間と割当が減る。`diagnostics` はweaveが作るものなので、どのモードでも保存する。

`:summary` の `summary` は、`:full` と同じ `selected_count`、`applied_count`、`issue_count`、`kinds` に加えて `aspects` を持つ。`aspects` はAspectの順に並ぶNamedTupleの列で、各要素は `aspect_index`、`registration_index`、`selected_count`、`applied_count`、`issue_count` を持つ。Aspectを特定できない診断は、全体の件数にだけ数える。

`:generated` のpreviewは、`render_preview` で `view=:generated` だけを表示でき、これが既定になる。`view=:comparison` を指定すると `ArgumentError` になる。`:summary` のpreviewはASTを持たないので、`render_preview` は `ArgumentError` になる。REPL等の `text/plain` 表示は、`:generated` では生成ASTを、`:summary` では全体とAspect別の件数を出す。

`WeavePreview` の型引数は、保存した項目の型を表す。既定の `:full` を含め、定数の `detail` を渡せば戻り値の型は1つの具体型に推論される。`:full` の各フィールドの型は従来どおり `Expr`、`Vector{AspectSelection}`、`Bool` である。`plans`、`cflow_entries`、`introduction_constructors` は型引数に含めず、`:full` ではVector、それ以外では `nothing` になる。`:full`、`:generated`、`:summary` 以外を渡すと、前処理やgeneratorの実行より前に `ArgumentError` になる。

```julia
using AspectWeaver

calls = Ref(0)
pc = PC(:call_function; pattern=:identity)
aspect = Aspect(pc, @AdviceBefore(jp -> (calls[] += 1; :(() -> nothing))))
input = :(identity(identity(1)))

full = preview_weave(input, [aspect])
generated = preview_weave(input, [aspect]; detail=:generated)
counts = preview_weave(input, [aspect]; detail=:summary)
@assert calls[] == 3 * 2
@assert generated.before === nothing && generated.selections === nothing
@assert occursin("Generated", render_preview(generated))
@assert counts.after === nothing
@assert counts.summary.selected_count == full.summary.selected_count == 2
@assert only(counts.summary.aspects).applied_count == 2
show(stdout, MIME"text/plain"(), counts)
```

```text
Per-aspect occurrences: selected=2, applied=2, issues=0
aspect 1 (registration 1): selected=2, applied=2, issues=0
```

### 2つのpreviewを比べる

`diff_previews(old, new)` は保存済みの2つのpreviewを比べ、変更前後で選択と診断がどう変わったかを返す。weaveやgeneratorを再実行せず、ASTも評価しない。生成ASTの構造の差分は扱わない。生成ASTを比べる場合は `render_preview` の出力や `preview.after` を使う。

```julia
using AspectWeaver

trace = Aspect(PC(:call_function; pattern=:identity), @AdviceBefore(jp -> :(() -> nothing)); name=:trace)
old = preview_weave(Meta.parseall("identity(1)\nsave(2)"; filename="app.jl"), [trace])
new = preview_weave(Meta.parseall("identity(1)\nidentity(2)"; filename="app.jl"), [trace])
@assert !diff_previews(old, old).changed

changes = diff_previews(old, new)
@assert changes.changed
row = only(changes.aspects)
@assert row.registration_index == 1
println(row.selected)
println(only(changes.newly_selected))
@assert isempty(changes.no_longer_selected) && isempty(changes.unmatched)
@assert isempty(changes.new_diagnostics)

counts = preview_weave(Meta.parseall("identity(1)\nidentity(2)"; filename="app.jl"), [trace]; detail=:summary)
reduced = diff_previews(old, counts)
@assert !reduced.locations_compared && reduced.newly_selected === nothing
@assert only(reduced.aspects).selected.delta == 1
```

```text
(old = 1, new = 2, delta = 1)
(registration_index = 1, kind = "call", file = "app.jl", line = 2, position = [4])
```

戻り値は `report_data` と同じ単純な値（NamedTuple、Vector、`String`、`Int`、`Bool`、`nothing`）で構成する。

| フィールド | 内容 |
| :--- | :--- |
| `old_detail` / `new_detail` | 各previewの `detail`（`"full"` または `"summary"`） |
| `locations_compared` | 両方が `detail=:full` で、選択位置を比べた場合に `true` |
| `changed` | 件数の増減がすべて0で、どの一覧も空の場合だけ `false` |
| `summary` | 全体の `selected_count`、`applied_count`、`issue_count` の増減（新 − 旧） |
| `aspects` | 件数が変わったAspect、または片方にだけあるAspect。各要素は `registration_index`、`old_aspect_index`、`new_aspect_index` と、`selected`、`applied`、`issues` の `(old, new, delta)` を持つ |
| `newly_selected` / `no_longer_selected` | 新しく選ばれた位置／選ばれなくなった位置。各要素は `registration_index`、`kind`、`file`、`line`、`position` を持つ |
| `unmatched` | 1対1に対応付けられない位置。上の項目に `old_count` と `new_count` を加える |
| `new_diagnostics` / `resolved_diagnostics` | 新しく出た診断／出なくなった診断。`matched` と `no_match` 以外の診断を対象とし、各要素は `code`、`registration_index`、`advices`、`locations`、`message`、`exception_type` を持つ |

Aspectは `registration_index` で対応付ける。これはAspectの列または設定snapshotの元の列での番号で、`filter_aspects` や `reorder_aspects` で列を変えても保たれる。片方にしかないAspectは、ない側の `aspect_index` が `nothing`、件数が0になる。previewはAspect名を保存しないため、名前では対応付けない。同じ番号に別のAspectを登録した2つのpreviewは、同じAspectとして比べる。

occurrenceの `id` は1回の調査の中でだけ有効なので、比較に使わない。選択位置は、`registration_index`、`kind`、`file`、`line`、AST位置の `position` がすべて等しいものを同じ位置とする。前に行を挿入すると行とAST位置が変わるため、同じ式も、外れた位置と新しい位置の組として出る。XML上の別occurrenceが同じAST位置に対応すると、同じ位置が複数回現れる。片方で2回以上現れる位置の件数が前後で異なる場合は、どれが対応するかを決められないので、`unmatched` に両方の件数を入れる。件数が同じなら変化なしとする。

診断は上の全フィールドが等しいものを同じ診断とする。同じ診断が複数ある場合は件数で比べ、増えた分を `new_diagnostics`、減った分を `resolved_diagnostics` に入れる。`message` のgensym名などは正規化しない。

Aspect別の件数は診断から数えるので、`detail=:summary` のpreviewも比べられる。片方でも `:summary` なら、occurrenceがないため位置は比べず、`newly_selected`、`no_longer_selected`、`unmatched` は `nothing` になる。`detail=:generated` のpreviewはAspectの `registration_index` を保存しないので、どちら側に渡しても `ArgumentError` になる。

### 複数のAspectが重なる位置を一覧する

`selection_overlap_report(preview)` は、`detail=:full` のpreviewから、Adviceを持つ2つ以上の別のAspectが配置される予定のoccurrenceを一覧する。同じ式にAdviceが重なるかどうかを、レビューの前に確かめる用途を想定している。

実行する処理は2つに分かれる。previewを作る `preview_weave` は、これまでどおりAdviceとIntroductionのgeneratorを実行する。`selection_overlap_report` は、保存済みの `selections`、`plans`、`diagnostics` を読むだけで、weave、選択、generatorの実行、ASTの評価をしない。previewも変更しないので、何度呼んでもgeneratorの実行回数は増えない。

```julia
using AspectWeaver

calls = Ref(0)
advice = @AdviceBefore(jp -> (calls[] += 1; :(() -> nothing)))
pc = PC(:call_function; pattern=:identity)
audit = Aspect(pc, advice; name=:audit)
trace = Aspect(pc, advice; name=:trace)
note = Aspect(pc, @AdviceNothing(); name=:note)
input = Meta.parseall("identity(1)"; filename="app.jl")

preview = preview_weave(input, [audit, trace, note])
generated = calls[]
row = only(selection_overlap_report(preview))
@assert calls[] == generated
println((row.kind, row.file, row.line))
for member in row.members
    println((member.aspect_index, member.registration_index, member.runtime_guarded))
end

reversed = preview_weave(input, [audit, trace, note]; precedence=[:trace => :audit])
println([m.registration_index for m in only(selection_overlap_report(reversed)).members])
```

```text
(:call, "app.jl", 1)
(1, 1, false)
(2, 2, false)
[2, 1]
```

戻り値は `SelectionOverlapRow` のVectorで、重なりがなければ空になる。各行は次のフィールドを持つ。

| フィールド | 内容 |
| :--- | :--- |
| `occurrence_id` | previewの中でだけ有効なoccurrenceの `id` |
| `kind` / `expression_type` | occurrenceの種類と式の型 |
| `file` / `line` / `position` | 位置。`file` と `line` は不明なら `nothing`。`position` はAST位置のタプル |
| `members` | Adviceを配置するAspectの `SelectionOverlapMember` のVector。2件以上になる |

`SelectionOverlapMember` は、`aspect_index`、`registration_index`、`plan_index`、`runtime_guarded` を持つ。`plan_index` は、`preview.plans` の中で、そのAspectがこのoccurrenceに配置する最初の予定の番号である。`runtime_guarded` は、そのAspect自身の選択がこのoccurrenceを実行時条件つきとして挙げている場合に `true` になる。Aspectごとに決まるので、同じ行のmemberで値が違ってよい。

数える対象は次のとおりである。

- 最終の状態が `:planned` の予定だけを数える。`:skipped_unsupported`、`:skipped_inactive`、`:skipped_generated` の予定は数えない。`@generated` 関数の拒否で取り下げた予定も、この状態のうち `:skipped_generated` か `:skipped_unsupported` になるので数えない。
- 保存済みの `:matched` 診断がAdviceを持つAspectだけを数える。`@AdviceNothing()` のAspectは予定が `:planned` になっても数えない。上の例の `note` は、memberに入らない。
- 同じAspectの予定が同じoccurrenceに複数あっても、1つのmemberとして数える。
- XML上の別occurrenceが同じAST位置に対応する場合は、別の行になる。`occurrence_id` が異なる。
- 行は、`preview.plans` の中で、Adviceを持つAspectの最初の `:planned` の予定が現れた順に並ぶ。そのoccurrenceが最初に現れた位置ではない。`occurrence_id` の順でもない。memberは各Aspectの最初の予定の順に並び、これは解決後の優先順位（高い方が先）である。`registration_index` で並べ替えない。`precedence` を指定すると、上の例のように `registration_index` が `[2, 1]` の順になる。`registration_index` は元の登録番号のまま、飛び番も保つ。

この一覧は静的な選択の結果であり、実行時の重なりを示さない。`runtime_guarded` なmemberは、実行時条件を満たさず適用されないことがある。Adviceが同時に動く保証、Adviceの段階ごとの実行順、相互の干渉、脆弱性、sandboxの有無は、この結果から分からない。レビューで確かめる位置を絞る手がかりとして使う。previewはAspect名を保存しないので、名前は含まない。

`detail=:generated` や `detail=:summary` のpreviewは、`selections` と `plans` を保存しないので `ArgumentError` になる。手で組み立てたり書き換えたりして、`selections`、`plans`、`diagnostics` が食い違うpreviewも `ArgumentError` になる。たとえば、予定のAspectに選択や `:matched` 診断がない場合、予定のoccurrenceがそのAspectの選択にない場合、`registration_index` が選択と予定で違う場合である。

### generatorの実行と例外

previewはAdviceとIntroductionのgeneratorを実行する（[調査APIが実行する処理](#調査APIが実行する処理)）。`strict=false` でも、次のようなものは送出される。

- callのcallee評価順を保存できない場合
- Pointcutの解析エラー
- 前処理やファイル読込みの失敗
- 独自generatorの例外

失敗した `preview_weave` の呼出しは `WeavePreview` を返さない。途中までの結果を調べるときは、同じ引数で `try_preview_weave` を呼ぶ。成功すれば `preview_weave` と同じ `WeavePreview` を返し、失敗すれば例外を送出せずに `PreviewFailure` を返す。`preview_weave` の動作は変わらず、同じ例外を送出する。`InterruptException` は `try_preview_weave` も送出する。

| 項目 | 内容 |
| :--- | :--- |
| `stage` | 失敗した工程。`:input`（引数の検査）、`:preprocess`（正規化とincludeの読込み）、`:introduction`（Introductionの適用）、`:selection`（AspectのPointcutの選択と、期待する件数の検査）、`:weave`（選択の入力を作った後の、Adviceの配置・生成とコードの出力）のどれか |
| `exception` / `backtrace` | `preview_weave` が送出する例外と、その `catch_backtrace()` |
| `rawinput` | 呼出しに渡した元ASTのコピー |
| `before` | 正規化済みのAST。前処理が終わっていなければ `nothing` |
| `selection_input` | Introduction適用後のAST。Introductionの適用が終わっていなければ `nothing` |
| `selections` / `plans` / `cflow_entries` / `introduction_constructors` | 失敗の時点までに記録した選択の結果、適用の予定、CFlowの入口、constructor。型は `WeavePreview` と同じ。weaveが最後まで進んだときだけ行う予定の取り下げは反映しない |
| `diagnostics` | 失敗の時点までの診断で、失敗の記録も含む。`WeavePreview.diagnostics` と同じく、`diagnostics` キーワードの配列に前からある記録は含まない |

`detail=:generated` と `detail=:summary` では `stage`、`exception`、`backtrace`、`diagnostics` だけを保存し、ほかの項目は `nothing` になる。`detail` の値やキーワードの誤りのように、weaveを始める前に失敗した場合は、`stage` が `:input`、ASTと一覧が `nothing`、`diagnostics` が空になる。

```julia
using AspectWeaver

input = Meta.parseall("identity(1)
identity(2)"; filename="failing.jl")
pc = PC(:call_function; pattern=:identity)
traced = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))
broken = Aspect(pc, @AdviceBefore(jp -> error("generator failed")))

failure = try_preview_weave(input, [traced, broken]; strict=false)
@assert failure isa PreviewFailure
@assert failure.stage === :weave
@assert failure.exception isa ErrorException
@assert length(failure.selections) == 2
@assert last(failure.diagnostics).exception === failure.exception
@assert try_preview_weave(input, [traced]) isa WeavePreview
```

外部の `diagnostics` 配列にも、これまでどおり途中までの診断が追加される。診断の種類と例外の区別は[変換結果の診断](diagnostics.md)を参照。

`preview_weave` も `call_scope=:fragment` を既定とし、AST、設定snapshot、bundle、`InspectionContext` のどれを渡す場合も `call_scope=:complete` を指定できる。選択APIは周囲の束縛を確かめずに候補を返すが、previewには[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)の条件が必要になる。選択できたことだけを根拠に `:complete` を指定しない。

## 選ばれる理由・選ばれない理由を調べる

`explain_selection(context, pointcut; occurrence=nothing)` は、[`InspectionContext`](inspection.md#準備済み入力を再利用する)の各occurrenceがPointcutに選ばれる理由、または選ばれない理由を返す。`occurrence` には、同じcontextで得た `select_joinpoints` や `suggest_pointcuts` の結果のoccurrence、またはその `id` を渡す。省略すると全occurrenceをid順に説明する。別のcontextのoccurrenceは、同じ `id`・位置・種類のoccurrenceがこのcontextにあればそれとして説明し、なければ `ArgumentError` になる。添字のない読出し、短絡評価と連鎖比較、引数の既定値は、それを選ぶPointcutのindexにだけあるoccurrenceで、idもindexごとに決まる。この種のoccurrenceは位置と種類で探し、指定したPointcutのindexにないときは `selected` と `explained` が `false` の行を返す。入力にこの3種類のうち2種類以上があると、数値の `id` だけでは対象を決められないので `ArgumentError` になる。occurrenceそのものを渡す。contextの前処理結果を使い、generatorは実行せず、プログラム本体も評価しない。

次の例は、module `Shop` 内の引数1個の `save_order` 呼出しだけを選ぶPointcutで、ほかの呼出しが選ばれない理由を確かめる。

```julia
using AspectWeaver

input = quote
    module Shop
    save_order(order)
    save_order(order, retries)
    end
    save_order(draft)
end
context = prepare_inspection_context(input)
pc = PC(:call_function; pattern=:save_order, argc=1) & WithinModule((:Shop,))
selection = select_joinpoints(context, pc)
@assert length(selection.occurrences) == 1

result = explain_selection(context, pc)
calls = filter(row -> row.kind == "call", result.occurrences)
@assert [row.selected for row in calls] == [true, false, false]
for row in calls
    println(row.id, " ", row.path, ": ", row.reason)
end

row = only(explain_selection(context, pc; occurrence=calls[2].id).occurrences)
for check in only(row.explanation.parts).checks
    println(check)
end
```

```text
2 /module[@name='Shop']/call[@name='save_order'][@argc='1']: selected
3 /module[@name='Shop']/call[@name='save_order'][@argc='2']: not selected: argc expected 1, found 2
4 /call[@name='save_order'][@argc='1']: not selected: no enclosing occurrence is selected by the Within scope (PC(:module; pattern=nothing, notbare=true, file="", line=0) & ModulePath((:Shop,)))
(check = "kind", status = "passed", expected = "FunctionCallNode", actual = "FunctionCallNode")
(check = "name", status = "passed", expected = "== save_order", actual = "save_order")
(check = "argc", status = "failed", expected = 1, actual = 2)
```

各occurrenceの `selected` は、同じcontextで `select_joinpoints(context, pointcut)` が選ぶかどうかと常に一致する。`|`・`&`・条件付きPointcutの各部分の `matched` も、その部分のPointcutを選択器で評価した結果である。説明は選択器と同じ判定関数で名前・引数個数・引数条件・タグなどを確かめ、その結果が選択器の結果を再現しない場合は理由を示さない。

結果は `report_data` と同じく、NamedTuple・Vector・文字列・数値・Bool・`nothing` だけからなる。`schema_version`、`report="selection_explanation"`、`pointcut`、`selected_count`、`occurrence_count`、`occurrences` を持つ。`occurrences` の各要素は、`report_data` のoccurrenceと同じ項目に加えて次の項目を持つ。

| 項目 | 読み方 |
| :--- | :--- |
| `selected` | 選択器がこのoccurrenceを選ぶかどうか |
| `explained` | すべての部分の理由を示せたかどうか |
| `reason` | 選ばれない理由の1文。選ばれた場合は `"selected"` |
| `explanation` | Pointcutの構造に沿った説明 |

`explanation` とその `parts` の各要素は、`pointcut`（表示形式）、`form`、`matched`、`explained`、`branch`、`checks`、`parts`、`note` を持つ。`form` は単独のPointcutなら `"leaf"`、`|` なら `"union"`、Pointcut同士の `&` なら `"intersection"`、`Except` なら `"except"`、条件付きなら `"filtered"`、説明を持たないPointcutなら `"custom"` である。`union`、`intersection`、`except` の `branch` は、一致した側を `"left"`・`"right"`・`"both"`・`"none"` で示す。`except` では左が `base`、右が `exclude` で、`base` が選び `exclude` に除かれたoccurrenceは `"both"` になり、理由は `not selected: excluded by` に続けて `exclude` の表示形式を示す。`filtered` の `parts` は、条件を除いたPointcutを1つ含む。

`checks` の各要素は `check`、`status`、`expected`、`actual` を持つ。leafでは、`kind`（occurrenceの構文の分類型）、`name`、`argc`、`argument_count`、`arguments`、`argument 2 type` のような最初に一致しない引数条件、`type`、`ref`、`op`、`iterc`、`syntax`、`notbare`、`mutable` を確かめる。`filtered` では条件ごとに1つ並ぶ。`Within` の `actual` は、条件を満たした最も近い外側のoccurrenceの `id` である。`InSourceFile` の `expected` は条件のpath、`actual` はoccurrenceに記録されたfileを `normpath` したもので、fileが不明か相対（`"none"` など）なら `nothing` になる。`AtSource` の `expected` は `path:3-5`（1行なら `path:3`）、`actual` は記録されたfileと代表の行を `file:4` の形で示し、不明な部分を `nothing` と書く。fileが違う、fileが不明か相対（`nothing:4`）、行が範囲の外、行が不明（`file:nothing`）のどれで一致しないかを、この2つの値で読み取れる。`HasKeyword` の `expected` はkeywordの名前と与えたfieldを `timeout; type = Real, hasdefault = true` の形で示す。`actual` は選択器が比べた宣言の全fieldを `timeout; type = nothing, hasdefault = false, variadic = false` の形で示し（注釈のない型は `nothing`）、条件を満たす宣言があればそれを、なければその名前の宣言を選ぶ。その名前のkeywordの宣言がない（位置引数・名前の前方一致・関数の定義でないoccurrence）ときは `nothing` になる。型・既定値・可変長のどれが合わないかを、この2つの値で読み取れる。`HasWhereUpperBound` の `expected` は求める上限を `<: Real`（`parameter` を指定すれば `T <: Real`）の形で示す。`actual` はmethod自身の `where` に明示した上限をソースの順に `S <: Vector{T}, T <: Real` の形で並べ、上限を明示していない（`where T`、下限だけ、引数の型の内側の `where`、関数の定義でないoccurrence）ときは `nothing` になる。`ReferenceKind` の `expected` は求めた種類（`index` または `field`）、`actual` は参照の読出しの最後の操作（参照の鎖の最も外側の段）の種類で、`a[1].g` では `field`、`a.f[1]` と `r[]` では `index` になる。参照の読出しでないoccurrence（代入など）では `nothing` になる。`PC(:default_argument)` のleafは、`kind`（`DefaultArgumentNode`）と、指定したfieldごとに `owner`・`parameter`・`keyword`・`position` を確かめる。`owner` と `parameter` の `expected` は `name` と同じく `== build` または `contains "b"` の形で示す。`actual` は、定義に書いた関数の名前（`Base.show` のような修飾した名前を含む）と引数の名前である。名前のない引数（`f(::Int = 1)`）では `parameter` の `actual` が `nothing` になり、空のString `""` にだけ一致する。`keyword` と `position` の `expected` は指定した値、`actual` は宣言の値である。`keyword` はkeyword引数なら `true` になり、`position` は位置引数またはkeyword引数の宣言の中で1から数えた番号になる。`status` は `"passed"`・`"failed"` のほか、`RuntimeIf`・`RuntimeArgs`・`RuntimeTarget`・`CFlow`・`CFlowBelow` では実行時に判定することを示す `"runtime"` になる。静的な選択は、これらの条件を満たすものとして扱う。`PointcutXPath`、独自のPointcut、独自の条件は理由を示せないため、`explained=false` と `note` を返す。その場合も `matched` は選択器の結果である。

名前のないkeywordの条件（`KAAny(nothing)` など）を含む引数条件が一致しないときは、最初に一致しない条件だけでなく、宣言に置けなかったkeywordの条件ごとに1つのcheckを並べる。比べる宣言が1つに決まれば `argument 2 type` のように一致しない項目を示し、名前を持つ条件にその名前の宣言がなければ `argument 2 name` の `actual` を `nothing` とする。比べる宣言が1つに決まらないときは `argument 1 keyword` となり、`expected` は条件、`actual` は比べた宣言の一覧（なければ `nothing`）である。条件を受け入れる宣言を別の条件が先に取ったときは、`actual` をその宣言にして末尾に `taken by argument 1` のように取った条件の番号を付ける。宣言に名前がない場合（`f(::Int)` など）、`name` の `actual` は空の名前ではなく `nothing` になる。

## 生成ASTの表示

前節の `preview` から、生成後だけを文字列またはIOへ出力する。

```julia
using AspectWeaver

input = :(identity(1))
pc = PC(:call_function; pattern=:identity)
selection = select_joinpoints(input, pc)
@assert length(selection.occurrences) == 1

aspect = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)); name=:trace)
records = WeaveDiagnostic[]
preview = preview_weave(input, [aspect]; sym_prefix=:example, diagnostics=records)
@assert preview.summary.selected_count == 1
@assert preview.summary.applied_count == 1
@assert preview.summary.issue_count == 0
@assert summarize_diagnostics(records) == preview.summary

generated = render_preview(preview; view=:generated)
@assert occursin("Generated", generated)
println(generated)

buffer = IOBuffer()
render_preview(buffer, preview; view=:comparison, linenumbers=true)
@assert !isempty(String(take!(buffer)))
```

```text
Generated (AST display):
$(Expr(:toplevel, :(((()->begin
          $(Expr(:meta, :inline))
          nothing
      end))()), :(identity(1))))
```

`view=:comparison` はIntroduction前と生成後のAST、選択箇所の位置と適用の予定（`plan=`）、CFlowの入口（`cflow entry` で始まる行）、Introductionが置く予定のconstructor（`introduction constructor` で始まる行）、診断の問題をラベル付きで表示する。`view=:generated` は生成後のASTだけを表示する。行番号は既定で隠し、`linenumbers=true` で表示する。REPL等の `text/plain` 表示も比較形式を使う。

occurrenceが多い場合は、`limit` keywordで表示する行数を抑えられる。occurrence、CFlowの入口、Introductionのconstructor、診断の問題の一覧をそれぞれ最大 `limit` 行表示し、残りは `... 3 more occurrence rows (limit=1)` のように件数だけを出す。ASTは常にすべて表示する。既定は上限なしで、負の値は `ArgumentError` になる。

表示は保存済みASTを読み、再weaveやgeneratorの再実行、コードの評価を行わない。表示した内容はJuliaのAST表示であり、そのまま再実行・再構築できるソースやテキスト差分としては保証しない。ASTそのものを調べる場合は `preview.after` を使う。

## 元のコードと織込み後のコードの動作を比べる

`compare_woven(code, aspects; ...)` は、`code` と `weave(code, aspects)` の結果をそれぞれ新しいModuleで1回ずつ評価し（元のコードが先）、指定した観測を比べる。元のコードも `weave` の出力と同じく最上位の文として評価するので、`quote` の中の `module` やマクロの定義と使用も動く。評価するModuleには `module` ブロックと同じ `include` を定義する。元のコードで `@attr` などこのパッケージのマクロを使う場合は、`setup=:(using AspectWeaver)` を渡す。テストでAdviceが元の動作を変えていないことを確かめるために使う。比べるのは指定した観測とこの実行だけで、一般的な同値性は示さない。weaveの失敗は比べずに送出する。

```julia
using AspectWeaver

code = quote
    save(x) = (push!(log, (:save, x)); x)
    save(order)
end
trace = Aspect(PC(:call_function; pattern=:save), @AdviceBefore(jp -> :(() -> push!(log, :trace))); name=:trace)
setup = quote
    log = Any[]
    order = [1, 2]
    (; order)
end

result = compare_woven(code, [trace]; setup, events=:log, identity=(_, state) -> (state.order,))
@assert !result.matched
@assert result[:value].matched && result[:identity].matched
@assert result[:events].woven == [:trace, (:save, [1, 2])]
show(stdout, MIME"text/plain"(), result)
println()

checked = assert_woven_matches(code, [trace]; setup, events=:log, intentional_events=(:trace,))
@assert checked.woven.events == [:trace, (:save, [1, 2])]

failing = Aspect(PC(:call_function; pattern=:save), @AdviceBefore(jp -> :(() -> error("rejected"))))
mismatch = compare_woven(code, [failing]; setup, compare=(:value, :exception))
@assert mismatch[:exception].woven === ErrorException
@assert mismatch[:value].woven === nothing
```

```text
Behavior comparison: 1 of 5 observations differ
  match    value
  match    value_type
  match    exception
  MISMATCH events
    native: Any[(:save, [1, 2])]
    woven:  Any[:trace, (:save, [1, 2])]
  match    identity
```

各回の実行は次の順に進む。

1. `setup` が新しいModuleを初期化し、`state` を返す。式ならそのModuleで評価し、関数なら `scope -> state` として呼ぶ。失敗は送出する。
2. `code`（元または織込み後）を評価し、`run` があればそれを評価する。`run` は式か関数 `(scope, state) -> value` で、最後の結果を返り値とする。どちらかの例外は送出せずに記録する。
3. `observe`、`events`、`counts` を評価する。2が例外で終わっても実行する。`identity` は正常に終了した場合だけ評価する。どれも式（Moduleで評価）か関数 `(scope, state)` である。

`compare` に観測の名前を並べる。省略時は `:value`、`:value_type`、`:exception` と、キーワードを指定した観測を比べる。

| 観測 | 比べる値 |
| :--- | :--- |
| `:value` | 返り値を `isequal` で比べる。例外で終わった場合は `nothing` |
| `:value_type` | 返り値の `typeof`。例外で終わった場合は `nothing`。型はそれぞれの実行のModuleから見た名前で比べるので、`code` が定義した型は他方の実行の同じ型と一致する。Adviceが挿入するclosureで番号がずれるため、closureや無名関数の型の名前にある `#` の後の連番は無視する |
| `:exception` | 例外がなければ `nothing`、あれば例外の型。型は `:value_type` と同じ方法で比べる。`exception_message=true` では型と `showerror` の文字列の組 |
| `:observation` | `observe` の結果を `isequal` で比べる |
| `:events` | `events` が返す集まりの要素を順に `isequal` で比べる。織込み後の事象のうち `intentional_events`（述語、または `in` で調べる集まり）に当たるものを先に除く |
| `:identity` | `identity` が返すオブジェクト（多くは `state` から取る）のうち、返り値と `===` であるものの番号。例外で終わった場合は `nothing` |
| `:counts` | `counts` の結果を `isequal` で比べる。評価回数を数えるカウンタを `setup` で用意して使う |

`events=:log` のようなSymbolや式は、そのModuleの変数を読む。キーワードを指定せずに `compare` で観測を要求すると `ArgumentError` になる。

結果は `BehaviorComparison` で、`matched`、観測ごとの `ObservationComparison`（`name`、`matched`、`native`、`woven`）の列 `observations`、各実行の記録 `native` と `woven`（`scope`、`state`、`value`、`threw`、`exception` と、除く前の `events` などの観測）、織込み後に評価したAST `woven_code` を持つ。`result[:events]` で名前から観測を取り出す。`threw` は例外で終わった場合に `true` となる。`throw(nothing)` と正常に `nothing` を返した実行は、`exception` の値がどちらも `nothing` でも区別できる。

完了した比較結果は `report_data(result)` または `report_json(result)` で保存できる。比較レポートは独立した `schema_version=1`、`report="behavior_comparison"`、`program_evaluated=true`、`runtime_validation="observations_compared"` を持つ。`matched` は結果に保存された全体の一致フラグであり、`mismatch_count` は `matched=false` の観測数である。`observations` には保存順に文字列の `name` と `matched` だけを入れ、`native` と `woven` にはそれぞれBoolの `threw` だけを入れる。手動で構築した結果の全体フラグと観測が食い違っていても、全体フラグは変更しない。

返り値、観測の値、例外の内容、実行状態、ASTは書き出さず、値の表示や走査、コードの再評価も行わない。各実行の記録にBoolの `threw` がない結果は変換エラーとなる。`report_json(io, result)` は変換やJSONへの符号化に失敗すると、`io` に何も書かない。

`assert_woven_matches` は同じ引数で比べ、すべて一致すれば結果を返し、一致しなければ違う観測の両方の値を表示する `BehaviorMismatchError` を送出する。AspectWeaverはTestに依存しないので、testsetの中で失敗として記録する場合は `@test compare_woven(code, aspects; ...).matched` と書く。織込みの設定は `weave_options=(; config, call_scope)` のように渡す。

### 保存したイベントの前提順序を確かめる

`check_event_order(result, rules; side=:woven)` は、保存済みの生のイベント列を検査する。各規則は `(:audit, :finish)` のような長さ2のTupleで、後の要素が現れるたびに、前の要素がそれより前に現れていることを要求する。前提イベントは消費しない。両方が同じ名前なら最初の出現は違反となる。対象イベントがない列と、記録された空の列は合格するため、イベントの存在は呼び出し側で別に確かめる。

`side` はSymbolの `:native` または `:woven` を受け付ける。規則とイベントの名前はSymbolまたは具体型のStringに限り、`:audit` と `"audit"` は区別する。不正なside、規則、記録の形、イベント要素は、値を表示せずに `ArgumentError` とする。規則を空にしてもイベント要素を検証する。

```julia
using AspectWeaver

result = compare_woven(:(begin push!(log, :finish); push!(log, :audit); 1 end), Aspect[];
    setup=:(log = Symbol[]), events=:log, compare=(:value,))
order = check_event_order(result, [(:audit, :finish)])
@assert result.matched
@assert !order.passed && order.status == "order_violation"
@assert order.violations == [(rule_index=1, event_index=1)]
```

返り値は `passed::Bool`、`status::String`、`side::String`、`event_count`、`rule_count::Int`、`violations` を持つNamedTupleである。`status` は `"success"`、`"order_violation"`、`"events_unavailable"` のいずれか。イベント未取得の `nothing` は、規則が空でも `passed=false`、`event_count=nothing`、違反列は空となる。取得済みなら `event_count` はIntとなる。違反は規則の指定順、その中ではイベントの出現順に、1始まりの `rule_index` と `event_index` だけを返す。重複規則の結果も残す。

この検査は実行やフックを再度呼び出さず、元の `matched`、観測、記録、`report_data` と `report_json` の出力を変えない。`compare=(:value,)` でも取得したイベントを検査でき、実行が例外で終わった後の記録も使える。`intentional_events` で比較から除外したイベントも、生の記録にあれば検査する。検査結果は既存のレポートへ自動では加えない。

## 調査APIが実行する処理

調査用のAPIも、入力の前処理やgeneratorを実行することがある。どのAPIも入力ASTは変更しない。

| API | 前処理 | AdviceとIntroductionのgenerator | 変換後のプログラム本体と生成したコールバック |
| :--- | :--- | :--- | :--- |
| `weave` | 実行する | 実行する | 評価しない。返したASTを呼出側が評価する |
| `preview_weave` | 実行する | 実行する | 評価しない |
| `try_preview_weave` | 実行する | 実行する | 評価しない |
| `select_joinpoints` | 実行する | 実行しない | 評価しない |
| `suggest_pointcuts` | 実行する | 実行しない | 評価しない |
| `inspect_support` | 実行する | 実行しない | 評価しない |
| `prepare_inspection_context` | 実行する | 実行しない | 評価しない |
| `explain_selection` | 実行しない。contextの前処理結果を使う | 実行しない | 評価しない |
| `report_data` | 実行しない | 実行しない | 評価しない |
| `diff_previews` | 実行しない | 実行しない | 評価しない |
| `selection_overlap_report` | 実行しない | 実行しない | 評価しない |
| `compare_woven` / `assert_woven_matches` | 実行する | 実行する | 新しいModuleで元のコードと共に評価する |

前処理では、引用されていないリテラルの `include` を `dir` を基準に読み込み、`@attr` を内部メタデータへ変換する。`@attr` の内側のマクロは展開せず、出力を評価するときに評価先のModuleで展開する。そのため、これらのAPIはファイル読込みの副作用を避ける用途には使えない。`InspectionContext` を渡した `suggest_pointcuts`、`select_joinpoints`、`preview_weave` は、作成時の前処理の結果を使う。generatorの動作を確かめる場合は、previewの呼出しも実行回数に数える。

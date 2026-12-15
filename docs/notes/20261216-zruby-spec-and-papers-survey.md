# ZRuby (tenderlove/zruby) の仕様と参照論文 — Rigor 型付けへの示唆

**Status:** research note, no design commitments.
**Date:** 2026-12-16。
**Sources surveyed:**

- リポジトリ [`tenderlove/zruby`](https://github.com/tenderlove/zruby) の `main` を、`3ef3627cc4e4ee36a1906f025940d052d4ae8fbd`（2026-12-15 09:21 -0800、PR #203 のマージ）で shallow clone して読んだ。読んだのは `README.md`、`docs/` の 4 本の PDF と `docs/c-extensions.md` の一覧、`src/frontend/` の型・SSA 関連ファイル、`src/shape.zig`、`src/object.zig` の `Atom` と `TypeSet`。
- Issue は 2026-12-16 時点の全 142 件（open 87、closed 55）を `gh issue view --json body,comments` で本文・コメントまで取得し、論文・DOI・外部 URL を検索した。PR 73 件は本文の外部 URL だけを走査した。論文の引用は見つからず、外部 URL は AI レビューのバッジ、`femto/egg`、`claude.com` だけだった。
- 各論文の書誌は Crossref API（`api.crossref.org/works/<DOI>`）で照合した。アブストラクトは、ZRuby 同梱の PDF、著者リポジトリの PDF、著者サイトのいずれかで本文を読んで確認した。

Rigor 側の照合先として、`docs/adr/0-concept.md`、`docs/adr/1-types.md`（§ "Subtyping and Gradual Consistency Are Separate"、§ "Fact Stability and Mutation Effects"）、`docs/adr/4-type-inference-engine.md`（Slice 5）、`docs/adr/5-robustness-principle.md`、`docs/adr/58-ivar-field-typing.md`、`docs/adr/135-mutable-value-floor.md`、`docs/adr/140-overload-selection-by-reach.md`、`CONTEXT.md`、`docs/internal-spec/effect-summaries.md`、`lib/rigor/inference/closure_escape_analyzer.rb` を開いた。既存の論文レビュー 3 本（下記 §4.0）とは重複しないようにした。

---

## 1. ZRuby 概要

- **何か:** Zig で書かれた Ruby 実装。パーサは Prism、GC は MMTk で、Ruby master（4.1）を対象とする。オブジェクトの関係と内部構造は CRuby に近い（[README § Description](https://github.com/tenderlove/zruby/blob/3ef3627cc4e4ee36a1906f025940d052d4ae8fbd/README.md)）。
- **動機と目標:** もともとは ZJIT に入れる前のコンパイラ技法を試す場として書かれた。今は「言語レベルのトレードオフ」、つまり言語機能の一部を手放して速度や実装の容易さを得る Ruby 実装を目標にしている。CRuby との 100% 互換は狙わず、よく使われるコードとイディオムへの高い互換を狙う。大規模アプリでの高速化は、大きなコンパイル単位の AOT と、動的コード向けの投機的 JIT の組み合わせで目指す（同 README）。
- **アーキテクチャ（README § Architecture）:**
  - VM はレジスタ型のバイトコードインタプリタ。RTL 命令は 64 bit 固定長で、レジスタは 19 本（割付可能 16、scratch 3）。
  - コンパイラは Prism AST から HIR（SSA の CFG）を作る。構築には Braun らの SSA 構築法を使う。最適化は HIR 上で行い、レジスタ割付（Wimmer の linear scan、lifetime holes あり）も HIR 上で行う。その後 LIR に下ろしてエンコードする。LIR から HIR に戻す lifter もある。
  - 型は「型 lattice」と、組み込みクラスの RBS コメントから引く（`tool/gentypes/main.zig` がビルド時に RBS をパースして表を作る）。
- **状況:** README § Roadmap によると、CRuby の `btest` は既知の失敗 7 件を除いて通り、`ruby/spec` の約 3,790 ファイル中約 2,970 が CI で走る。CRuby より遅いことは README 自身が認めている。ロードマップは Phase 1（互換性）、Phase 2（最適化コンパイラ: #13〜#19）、Phase 3（閉世界コンパイル #22、AOT #25、投機的 JIT #26）、Phase 4（FFI、`ZRuby::Types.of` など）の 4 段。
- **開発体制:** PR は vouch 済みの貢献者からしか受け付けない（README § Contributing）。Issue の大半（#29〜#131）は `ruby/spec` のディレクトリ別 burn-down チケット。

## 2. 仕様・設計（型付けに関係する部分を中心に）

### 2.1 CRuby との意図的な非互換（README § Incompatibilities with CRuby）

いずれも最適化のために言語の自由度を削る決定。

| 決定 | 内容 | 型・最適化への効き方 |
| --- | --- | --- |
| `eval` / `binding` の別名呼び出し禁止 | `alias my_eval eval` 経由の呼び出しはエラー | ローカル変数を、CRuby ができない形で最適化できる |
| 文字列エンコーディングは UTF-8 と binary のみ | `force_encoding("Shift_JIS")` は拒否する | 文字列表現が単純になる |
| 文字列リテラルは既定で frozen | `# frozen_string_literal: false` でオプトアウト | 不変性の事実 |
| `Time` は不変 | `Time#utc` などは新しいインスタンスを返す | 同上 |
| **RBS コメントを強制** | `#: (Integer) -> String` を可能ならコンパイル時に、無理なら実行時に検査する。失敗は rescue できない fatal error | 型注釈を「信頼できる事実」に昇格させる |
| **組み込みメソッドの再定義禁止** | `Integer#+` などは monkey patch できない（`ZRUBY_RELAXED=1` で緩和） | 定数畳み込みと静的束縛の前提になる |
| `# @frozen` / `# @final` | `@frozen` はメソッド再定義を、`@final` はサブクラスでの override や（クラスに付けた場合）継承を禁じる | 静的束縛（#13 の lazy bind）の根拠になる |

### 2.2 型 lattice（`src/frontend/type_lattice.zig`、`src/object.zig`）

- **値の型は `TypeSet`:** atom 集合（`fixnum`、`bignum`、`flonum`、`heap_float`、`symbol`、`nil`、`true_`、`false_`、`string`、`array`、`hash`、`object` など）と、クラス事実 `Class = any | inexact(name) | exact(name)` の組（[`src/object.zig`](https://github.com/tenderlove/zruby/blob/3ef3627cc4e4ee36a1906f025940d052d4ae8fbd/src/object.zig) の `Atom` と `TypeSet`）。合流点で `exact` が残るのは両側とも `exact` のときだけ（`Class.join`）。表現（atom）とクラス名を分けて持つので、ガードは実行時に `Value.atomOf` で同じ集合を検査できる。
- **RBS オーバーロードからの戻り値規則（`ReturnTable.get`）:** 静的に束縛された呼び出しの戻り値を組み込み RBS から引く。ソース中のコメントは、引数の atom と重なるオーバーロードの戻り値を合わせるが、それが許されるのは、重なるオーバーロード群が各引数の atom を**すべて覆う**ときだけだとしている。覆わなければ、同じ arity の全オーバーロードの戻り値を合わせる。コメントの理由は「最初の一致を取るのは unsound（`Array#*` は `(Integer) -> Array | (String) -> String`）」で、注釈にない経路（`coerce` や暗黙変換）を引数が通りうるからだという。
- **静的型エラーは「交わりが空」のときだけ（`checkTypes`）:** `checkdecl` の入力型と宣言型の交わりが空で、かつ入力型が ⊥ でないときにだけ、コンパイル時に `expected X, got Y` を出す。静的に束縛した呼び出しが、どのオーバーロードにも合わない場合も同様。それ以外は実行時検査に回す。
- **ガードによる絞り込み:** 同一の値に対する同一の `guardtype` が支配関係で上にあれば別名化し（「ある読みへのテストが他の読みも絞る」）、`cond` しか到達しない分岐の先頭に絞った `guardtype` を置く（`type_lattice.zig` の 584 行目と 651 行目付近のコメント）。
- **`Kernel#is_a?` と `Module#===` は final** なので、sealed なコードではレシーバのクラスに関係なく畳み込める。

### 2.3 宣言型の強制と ivar 型（README § Types、#14、#24）

- ivar 型は Sorbet の RBS コメント構文で書く。`attr_*` の上の `#:` か、`initialize` 内の代入の後ろの `#:` で、型はクラス全体に適用される。`initialize` の最上位での**最初の**書き込みが型付き引数からの直代入なら、その引数の型を引き継ぐ。ivar 1 つにつき型は 1 つで、二重宣言はエラー（README）。
- `Array[Integer]` や `Hash[String, Integer]` は束縛時の型引数を**格納のたびに検査する**。型引数で束縛した Array/Hash は ivar を持てない（README）。
- **#14「Track implicit types on instance variables」**（[issue](https://github.com/tenderlove/zruby/issues/14)）は、宣言のない ivar の型を shape で追跡する計画。設計上の問いとして次が挙がっている。
  - 事実を置く場所: shape transition ごとか、クラスごとか、両方か。同じクラスのオブジェクトでも shape の経路は異なりうる。
  - 記録する内容: 格納のたびに広がる `TypeSet`。`@foo` は代入までは `{nil, B}`、代入後は `B`。
  - **deopt なしの健全性:** AOT 前提なので、後から別の型が格納されても、狭い事実で作ったコードを壊してはならない。案はガードと slow path、依存の記録と再コンパイル、trusted code と `@frozen` / `@final` に限って事実を信頼する、の 3 つ。
  - 未初期化読み: 全コンストラクタ経路が代入しない限り、`nil` は集合に残る。
  - 関連として #13（exact class facts）を挙げ、Prior art 節で後述の論文を引いている。
- **#24**（[issue](https://github.com/tenderlove/zruby/issues/24)）は `ZRuby::Types.of` の公開を扱う。現状はオーバーロードが平坦化されて `Integer | String` に合併されてしまうこと（「`go(1)` が Integer を返すことはない」）を、記録のバグとして挙げている。union や generics、`untyped`、`void` を実行時の型オブジェクトでどう返すかは未解決。

### 2.4 shape（`src/shape.zig`）

shape の transition は ivar が取るスロットを表す。素の ivar はその名前で、宣言のある ivar は `DeclTable` 上の位置で表す。宣言そのものと、割り当て時に束縛された型パラメータも edge として載る（`shape.zig` の 82〜87 行目のコメント）。1 つのクラスが 2 番目以降の子 shape を足しすぎると、そのオブジェクトは "complex" に落ちる（16 行目）。#14 は、この transition に「格納された値の型」も記録する案を出している。

### 2.5 フロー解析・エフェクト・エスケープ

- **SSA 構築:** Braun らの方式（`src/frontend/scope.zig`、`compiler.zig`）。trivial phi は不動点で除去し（`scope.zig` の 375 行目）、ループヘッダは latch が埋まった時点で seal する（`memory_ssa.zig`）。
- **MemorySSA:** CFG ができた後に、Braun らの同じアルゴリズムでメモリアクセスの SSA を作る（[`src/frontend/memory_ssa.zig`](https://github.com/tenderlove/zruby/blob/3ef3627cc4e4ee36a1906f025940d052d4ae8fbd/src/frontend/memory_ssa.zig) の 36 行目）。表示は LLVM の `-print-memoryssa` に倣う（`src/printers/ascii.zig`）。
- **割り当てサイト単位のヒープ（`src/frontend/heap_ssa.zig`）:** 新しく割り当てた可変コンテナに private heap を割り当て、エスケープを伝播させる。エスケープしていない heap への store は観測できないので削除する。
- **#15「Captured locals stay env-resident in loops」**（[issue](https://github.com/tenderlove/zruby/issues/15)）: ブロックがローカルを捕捉すると、以後の読み書きはすべて env 経由になる。`Array#each` がブロックを保持するかもしれないと仮定せざるをえないのが原因。提案は「`yield` するだけのメソッド（trusted builtins、RBS、`&blk` のエスケープ解析）に渡したブロックは、呼び出しより長生きしない」と知ることで、Rigor の closure escape 分類と同じ問いになっている（§4.2）。
- **#16**（インライナ）と **#17**（Briggs/Cooper/Simpson の DVNT による GVN）では、「純粋で型付きの命令だけが併合対象。動的な `call ... %+` は、エフェクトが純粋だと言わない限り併合してはならない」と書かれている。
- **#22**（閉世界コンパイル）は、gem やアプリ全体を単位とし、単位内で `eval`、クラスの再オープン、`const_set`、monkey patch などをどこまで禁じるかを設計課題にしている。

## 3. 参照論文一覧

「引用箇所」が ZRuby 側の出典。書誌は Crossref と論文本体の表紙で照合した。

| # | 論文（著者 / 会議・誌 / 年 / リンク） | 照合 | ZRuby での引用箇所 | ZRuby での用途 |
| --- | --- | --- | --- | --- |
| P1 | **An Object Storage Model for the Truffle Language Implementation Framework** — Andreas Wöß, Christian Wirth, Daniele Bonetta, Chris Seaton, Christian Humer, Hanspeter Mössenböck / PPPJ '14, pp. 133–144 / 2014 / [doi:10.1145/2647508.2647517](https://doi.org/10.1145/2647508.2647517) | 確認済（Crossref、同梱 PDF の表紙） | [#14 Prior art](https://github.com/tenderlove/zruby/issues/14)、[`docs/pppj14-om.pdf`](https://github.com/tenderlove/zruby/blob/3ef3627cc4e4ee36a1906f025940d052d4ae8fbd/docs/pppj14-om.pdf) | shape の各 property に型付き location を持たせ、型が広がったら新しい shape へ移す方式。#14 の「transition に型を記録する」案にいちばん近い先行例として挙げられている |
| P2 | **Efficient and Thread-Safe Objects for Dynamically-Typed Languages** — Benoit Daloze, Stefan Marr, Daniele Bonetta, Hanspeter Mössenböck / OOPSLA 2016, pp. 642–659 / 2016 / [doi:10.1145/2983990.2984001](https://doi.org/10.1145/2983990.2984001) | 確認済（Crossref、KAR の著者稿） | [#14 Prior art](https://github.com/tenderlove/zruby/issues/14) | 同じ shape モデルに shared/thread-safe objects を足したもの。型付き location と並行書き込みの相互作用の参考として挙げられている |
| P3 | **Specialising Dynamic Techniques for Implementing the Ruby Programming Language** — Chris Seaton / PhD thesis, University of Manchester / 2015 / [PDF](https://chrisseaton.com/phd/specialising-ruby.pdf) | 確認済（PDF の表紙: "A thesis submitted to the University of Manchester … 2015"） | [#14 Prior art](https://github.com/tenderlove/zruby/issues/14) | TruffleRuby のオブジェクトモデルと型付き ivar 格納を、Ruby の文脈で説明した資料として挙げられている |
| P4 | **Storage Strategies for Collections in Dynamically Typed Languages** — Carl Friedrich Bolz, Lukas Diekmann, Laurence Tratt / OOPSLA '13, pp. 167–182 / 2013 / [doi:10.1145/2509136.2509531](https://doi.org/10.1145/2509136.2509531) | 確認済（Crossref、同梱 PDF の表紙） | [#14 Prior art](https://github.com/tenderlove/zruby/issues/14)、[`docs/2509136.2509531.pdf`](https://github.com/tenderlove/zruby/blob/3ef3627cc4e4ee36a1906f025940d052d4ae8fbd/docs/2509136.2509531.pdf) | オブジェクトのフィールドではなく、コレクションの要素型に同じ考え方を当てたものとして挙げられている |
| P5 | **Value Numbering** — Preston Briggs, Keith D. Cooper, L. Taylor Simpson / Software: Practice and Experience 27(6), pp. 701–724 / 1997 / [doi:10.1002/(SICI)1097-024X(199706)27:6<701::AID-SPE104>3.0.CO;2-0](https://doi.org/10.1002/(SICI)1097-024X(199706)27:6%3C701::AID-SPE104%3E3.0.CO;2-0) | 書誌は確認済（Crossref）。本文は未読（Wiley は有料） | [#17](https://github.com/tenderlove/zruby/issues/17) | GVN をハッシュベースの支配木値番号付け（DVNT、Figure 4）で実装する計画 |
| P6 | **Simple and Efficient Construction of Static Single Assignment Form** — Matthias Braun, Sebastian Buchwald, Sebastian Hack, Roland Leißa, Christoph Mallon, Andreas Zwinkau / CC 2013, LNCS 7791, pp. 102–122 / 2013 / [doi:10.1007/978-3-642-37051-9_6](https://doi.org/10.1007/978-3-642-37051-9_6) | 確認済（Crossref、著者 PDF） | [README § Compiler](https://github.com/tenderlove/zruby/blob/3ef3627cc4e4ee36a1906f025940d052d4ae8fbd/README.md)（[PDF](https://c9x.me/compile/bib/braun13cc.pdf) へのリンク）、`src/frontend/scope.zig`、`compiler.zig`、`memory_ssa.zig`、`src/backends/vm/lift.zig` | AST から直接 SSA HIR を作る。MemorySSA の構築と、LIR から HIR への lift にも同じ方式を使う |
| P7 | **Linear Scan Register Allocation on SSA Form** — Christian Wimmer, Michael Franz / CGO '10, pp. 170–179 / 2010 / [doi:10.1145/1772954.1772979](https://doi.org/10.1145/1772954.1772979) | 確認済（Crossref、同梱 PDF の表紙） | [`docs/1772954.1772979.pdf`](https://github.com/tenderlove/zruby/blob/3ef3627cc4e4ee36a1906f025940d052d4ae8fbd/docs/1772954.1772979.pdf)、`src/frontend/function.zig`（"Paper Figure 4"、"Wimmer CFG"） | HIR 上の live interval 構築（逆向きパス）とループ検出 |
| P8 | **Optimized Interval Splitting in a Linear Scan Register Allocator** — Christian Wimmer, Hanspeter Mössenböck / VEE '05, pp. 132–141 / 2005 / [doi:10.1145/1064979.1064998](https://doi.org/10.1145/1064979.1064998) | 確認済（Crossref、同梱 PDF の表紙） | [`docs/p132-wimmer.pdf`](https://github.com/tenderlove/zruby/blob/3ef3627cc4e4ee36a1906f025940d052d4ae8fbd/docs/p132-wimmer.pdf)、`src/backends/regalloc.zig`（"Wimmer Figure 2/4/5"、"Paper §5.2"） | linear scan 本体（`freeUntilPos`、`nextUsePos`、スピル、register hint） |
| P9 | **A Simple, Fast Dominance Algorithm** — Keith D. Cooper, Timothy J. Harvey, Ken Kennedy / Rice Computer Science TR-06-33870 / 年は PDF に記載なし / [PDF](https://c9x.me/compile/bib/quickdom.pdf) | 題名・著者・TR 番号は PDF 表紙で確認。雑誌版の書誌は未確認（§5） | [`src/frontend/dominators.zig`](https://github.com/tenderlove/zruby/blob/3ef3627cc4e4ee36a1906f025940d052d4ae8fbd/src/frontend/dominators.zig) の 5 行目 | 支配木（GVN #17、ガードの別名化、MemorySSA の前提） |
| P10 | **Detecting Equality of Variables in Programs** — Bowen Alpern, Mark N. Wegman, F. Kenneth Zadeck / POPL '88, pp. 1–11 / 1988 / [doi:10.1145/73560.73561](https://doi.org/10.1145/73560.73561) | 書誌は確認済（Crossref）。ZRuby 側は "AWZ" という略称で触れるだけで、題名を引いていない | [#17](https://github.com/tenderlove/zruby/issues/17)（"unlike the partitioning (AWZ) approach"） | 採らなかった代替（分割型の値番号付け）として言及 |

**論文以外の先行事例**（#14 が引くもの。論文ではないので表に入れていない）: V8 ブログの [The story of a V8 performance cliff in React](https://v8.dev/blog/react-cliff)（2019）と [Fast properties in V8](https://v8.dev/blog/fast-properties)（2017）。map にフィールド表現と（HeapObject なら）フィールドの map を記録し、型が広がると map を deprecate して遅延移行し、依存するコードを無効化する仕組み。ほかに LLVM の MemorySSA 表記（`ascii.zig`）、ZJIT の parallel copy の移植（`src/utils/parcopy.zig`）、SpiderMonkey の iongraph の JSON 形式（`src/printers/iongraph.zig`）がある。

## 4. Rigor への示唆

### 4.0 前提の差と既存レビューとの関係

ZRuby は**最適化コンパイラ**で、Rigor は **false positive を健全性より重く見る gradual な検査器**（ADR-0、ADR-5、ADR-1 § "Trinary Certainty"）。前提の違いは次のとおり。

- **健全性の向きが逆。** ZRuby の事実は「最適化しても挙動が変わらない」ことを保証するためにあり、外れれば fatal error か deopt になる。Rigor は事実が外れれば、正しいプログラムへの誤報になる。ZRuby が求める「狭い事実の安全性」は、Rigor では「狭い事実を誤報の燃料にしないこと」に読み替える必要がある。
- **実行時情報。** P1〜P4 はどれも実行時プロファイルか、実行時の表現切り替え（deopt や移行）を前提にしている。Rigor は実行時に関与しない（ADR-0 § 1 "Zero Runtime Overhead"）ので、移せるのはデータ構造と経験的知見だけ。
- **閉世界。** ZRuby は組み込みメソッドの再定義を禁じ、`@final` や（将来は）閉世界単位で静的束縛を得る。Rigor は再オープンや surface write を開いたまま扱う（`CONTEXT.md` の "reopening"、"surface write"）。ZRuby の畳み込みの前提を Rigor がそのまま借りることはできない。

既存の論文レビューのうち、[Matsumoto & Minamide 2010](20260518-matsumoto-2010-cfa-rigor-review.md) は Ruby の CFA、[Ren et al. 2013](20260712-ren-2013-ruby-type-checker-rigor-review.md) は rtc の実行時型検査、[TypeProf internals survey](20260531-typeprof-internals-survey.md) は全プログラム抽象解釈を扱っている。今回の論文群（オブジェクトモデル、コレクション表現、SSA や値番号付け）と重なる論文はない。ZRuby の「RBS を実行時に強制する」という立場は Ren 2013 の rtc と同系統なので、あちらのレビューの論点（注釈を実行時契約にする意味）がそのまま当てはまる。

### 4.1 テーマ A — オブジェクトのフィールド型（ivar）と shape

**P1 Wöß et al. 2014（Truffle OSM）— 評価: 高**
一行理由: 「ivar の型をフィールドごとの location 型として持ち、格納で単調に一般化する」データ構造が、Rigor の class-ivar index に欠けている「どの構築経路でその型になったか」の軸を補える。

- 本文で確認した内容: shape は property 名から location への写像で、property の集合が変わるたびに新しい shape になり、transition map で後続の shape を共有する（PDF § 3）。location は int、long、double、boolean、Object と型付けされる。#14 の要約によれば、合わない型を格納するとより一般的な location を持つ新しい shape に移る。
- Rigor での受け皿: [`docs/adr/58-ivar-field-typing.md`](../adr/58-ivar-field-typing.md) は、class-ivar pre-pass が `@x = …` をクラス全体でフロー非感応に合併することを前提に、**declaration-sourced nil**（ctor の seed と、メソッドをまたいだ書き込みの合併から来る nil）を診断の燃料にしないと決めている。`CONTEXT.md` の "declaration-sourced" も同じ語。担当は `lib/rigor/inference/scope_indexer/class_ivar_index.rb`（`docs/agents/code-map.md` によれば `ClassIvarIndex.build_class_ivar_index`）。
- 移せそうな技法: shape tree の「同じクラスのオブジェクトが異なる経路で ivar を得る」という見方を静的に写すと、**コンストラクタ経路ごとの ivar 集合と型**になる。#14 の "Uninitialized reads … `nil` stays in the set unless every constructor path assigns the ivar" は、ADR-58 の ctor definite assignment と同じ問題を、shape 経路という別の座標で述べている。経路ごとの型を持てば、「この経路で作られたオブジェクトでは `@next` が必ず代入されている」と言える場面が増える可能性がある。
- 移らない前提: Truffle は型が広がったら deopt する。Rigor にはそれに当たるものがなく、型の一般化はすべての書き込みを見た上での合併になる。精度を上げると ADR-58 の FP クラスを悪化させうるという ADR-58 自身の警告（"*adding* precision … would make the FP class worse"）が優先する。

**P2 Daloze et al. 2016（thread-safe objects）— 評価: 低**
一行理由: 並行書き込み下での object model の安全性は VM の実装課題で、静的型の問いにはならない。

- 本文で確認した内容: フィールド読みに同期を要さず、スレッド間で共有されたオブジェクトへの書き込みだけを同期させる。スレッドローカルなオブジェクトでは peak 性能のオーバーヘッドが 0、並列ベンチマークでは平均 3%（アブストラクト）。
- Rigor との接点: 「共有されたオブジェクトだけ扱いを変える」という区別は、Rigor のエフェクト側にある frame-owned と escaped の区別（`docs/internal-spec/effect-summaries.md` の 138〜144 行目: 新しく割り当てられエスケープしないローカルは frame-owned）と形が似ている。ただ Rigor 側はすでにより保守的な方向（"strictly more conservative than 'escaped before the mutating call'"）で決着しているので、この論文から足せるものは見当たらない。

**P3 Seaton 2015（TruffleRuby 博士論文）— 評価: 中**
一行理由: Ruby のメタプログラミング（動的なメソッド名による `send` など）を「値に特殊化する」という発想は、Rigor が静的なリテラル引数で `send` や `define_method` を解決するときの、実行時側の対応物にあたる。

- 本文で確認した内容: アブストラクトは、通常のデータフローや制御フローを超えた条件（動的なメソッド名や変数名、デバッガのブレークポイント、トレース）にプロファイル駆動の特殊化を広げると述べている。第 5 章 "Optimising Metaprogramming in Dynamic Languages" の中心は dispatch chain（§ 5.4）。
- Rigor での受け皿: メタプログラミングはプラグイン API に寄せる（ADR-0 § 3、AGENTS.md "CLI-first; keep metaprogramming support in the plugin API"）。第 5 章で Ruby の実コードがどんなメタプログラミングを内側のループで使っているかという調査部分は、プラグインやコアでどのパターンを優先するかの判断材料になりうる。特殊化そのもの（実行時の値に依存する）は移らない。
- 注意: ivar の型付き格納の説明について #14 は「informally」と書いている。本稿ではその章を特定しておらず、§5 に残す。

### 4.2 テーマ B — コレクションの要素型

**P4 Bolz, Diekmann, Tratt 2013（storage strategies）— 評価: 高**
一行理由: 「同種要素のコレクションは後から異種化することがまれで、異種化するなら早い」という仮説を、実プログラムで定量検証している。Rigor が `Tuple` や `HashShape` をいつ一般化型に落とすか（ADR-135 の mutable-value floor）を決めるときの、数少ない経験的な根拠になる。

- 本文で確認した内容: 仮説 H1 は、プリミティブ型の要素だけを持つ同種コレクションが後で異種化するのはまれだというもの、H2 は異種化が起きても少数の要素を足した時点で起きるというもの（§ 3）。§ 5.6 の検証では、最適化された storage strategy を使うコレクションのうち、後で異種化したのは全体平均で 10% 弱、StringList では 15% 強。ただし Feedparser や orm のように、その倍以上が異種化するベンチマークもある。PyPy での実装で、実 Python プログラムのベンチマークが 18% 速くなった（アブストラクト）。
- Rigor での受け皿: [`docs/adr/135-mutable-value-floor.md`](../adr/135-mutable-value-floor.md) は、可変オブジェクトについて値精度の答え（tuple のスロット、hash shape のキーなど）を保ち、変更の検出漏れが正しいプログラムへの誤答になる、という 84 件の issue に共通する機構を、正の証明側に倒した。ADR-4 Slice 5 は `[1, 2, 3]` を `Tuple[Constant[1], …]` に上げ、射影では `Array[1 | 2 | 3]` で dispatch する。
- 移せそうな知見: 「要素が同種のまま」という事実は、Python の実データでは 9 割程度保たれる。だから変更が入ったときに精密な `Tuple` を捨てて**要素型の union を保った `Array[E]` に落とす**のは、多くの場合に失うものが少ない。逆に「異種化しないはず」と仮定して `Array[E]` への `<<` を E 以外で警告すると、残りの 1 割（ベンチマークによっては 2 割以上）で誤報になる。ZRuby が `Array[Integer]` の格納違反を fatal にできるのは、ユーザーが注釈で明示したときだけで、推論型でそうしているわけではない（README § Types）。この線引きは、Rigor の「推論型は誤報の燃料にしない」側と整合する。
- 移らない前提: 対象は Python（PyPy）で、Ruby で同じ比率になるかは未測定。プリミティブ型（int、float、str）の同種性だけを測っており、Rigor の `Constant` 精度（リテラル値そのもの）の保持率は別の問いになる。

### 4.3 テーマ C — SSA、値番号付け、支配関係

**P6 Braun et al. 2013（AST からの直接 SSA 構築）— 評価: 中**
一行理由: 完成していない CFG 上で、ブロックの seal と trivial phi の除去を使って、AST を一度歩くだけで SSA を作る。Rigor のループや captured local の扱いを、「ローカルの値の合流」として整理し直すときの参照になる。

- 本文で確認した内容: 事前の解析なしに AST やバイトコードから SSA ベースの IR を直接作り、構築中も常に SSA を保つ。完成すると minimal で pruned な SSA になり、実行時間は Cytron らの方式と同等（アブストラクト）。支配木も iterated dominance frontier も要らない（§ 1）。
- Rigor との対応: Rigor はブランチごとに不変の `Scope` スナップショットを持ち、合流で join する（ADR-1 § "Fact Stability and Mutation Effects"）。Braun 方式の「未 seal のブロック（ループヘッダ）では仮の phi を置き、latch が埋まったら確定する」という手順は、ループ本体を固定点まで回すことの別の定式化にあたる。trivial phi の除去（すべての入力が同じ値なら phi を消す）は、join の結果が片側と同じ型なら新しい union を作らない、という Rigor 側の最適化と同じ形をしている。
- ZRuby の使い方で示唆的なのは、**同じアルゴリズムを MemorySSA（ヒープ状態）にも使っている**点（`memory_ssa.zig`）。Rigor の object-content facts の無効化（ADR-1 は「unknown method call は escape しうるターゲットのヒープ事実を無効化する」と定め、ADR-135 は positive proof を求める）を、ローカルと同じ合流規則でヒープ状態のトークンに持たせる設計の先行例になる。ただし Rigor は SSA を持たない AST walker で（`lib/` と binding spec に SSA や dominator の語はない）、この方式の導入は表現の大改造になる。中とするのは発想の参照としてで、実装の候補としてではない。

**P5 Briggs, Cooper, Simpson 1997（Value Numbering）— 評価: 低**
一行理由: 値番号付けは同値な式を併合する最適化で、Rigor の型付けに効くのは「純粋な呼び出しの結果を覚える」ことに限られ、それはすでに ADR-1 の purity policy が扱っている。

- ZRuby #17 自身が「動的な `call` はエフェクトが純粋だと言わない限り併合しない」と書いている。これは Rigor の "Methods are treated as impure by default"（ADR-1 § "Fact Stability and Mutation Effects"）と同じ規則。式の同値類を使って、同じ式を 2 度読んだときに絞り込みを共有する（`if a.b; a.b.foo`）という応用はありうるが、Rigor は purity を根拠にした remembered value でそれを扱う方針をすでに持っている。本文は未読（§5）。

**P9 Cooper, Harvey, Kennedy（Simple, Fast Dominance）— 評価: 低**
一行理由: 支配木の構築法で、Rigor は支配木を使わない。ZRuby ではガードの別名化（支配するガードが後続の読みを絞る）の前提になっているが、Rigor の同じ効果はスナップショットの継承で得ている。

**P10 Alpern, Wegman, Zadeck 1988 — 評価: 低**
一行理由: ZRuby が採らなかった代替として名前を挙げているだけで、Rigor への接点もない。

### 4.4 テーマ D — レジスタ割付

**P7 Wimmer & Franz 2010 / P8 Wimmer & Mössenböck 2005 — 評価: 低**
一行理由: バックエンドのレジスタ割付で、型付けとは無関係。網羅のために挙げる。

### 4.5 論文ではなく ZRuby 自身の設計から得られる示唆

論文より、ZRuby の設計判断そのものの方が Rigor に近い。どれも ZRuby のソースと Issue による。

1. **静的エラーは「交わりが空」のときだけ。** `checkTypes` は `in ∩ declared = ⊥`（かつ `in ≠ ⊥`）でしか静的エラーを出さず、それ以外は実行時に回す（§2.2）。これは Rigor の trinary（`yes` / `no` / `maybe`）で、`no` だけを報告し `maybe` を報告しない姿勢と同じ形をしている（ADR-1 § "Trinary Certainty Is Not a Proof System Shortcut"）。最適化コンパイラも、誤った静的拒否を避ける同じ線に着地している。
2. **オーバーロード選択は「到達するもの全部」で、位置では決めない。** `ReturnTable.get` は、引数と重なるオーバーロードが引数の atom を覆うときだけその戻り値の合併を使い、覆わなければ同じ arity の全オーバーロードの合併に戻す。「最初の一致は unsound」という理由付けも含め、[`docs/adr/140-overload-selection-by-reach.md`](../adr/140-overload-selection-by-reach.md)（"position must not decide"）と独立に同じ結論に達している。覆わない場合に `coerce` や暗黙変換の経路を考える点は、ADR-140 が挙げる `1 + my_num`（`coerce` を定義した `Numeric` サブクラス）の例と同じ問題を見ている。
3. **ブロックのエスケープ。** #15 の「`yield` するだけのメソッドに渡したブロックは呼び出しより長生きしない」は、Rigor の `lib/rigor/inference/closure_escape_analyzer.rb` の `:non_escaping` / `:escaping` / `:unknown` 分類と同じ問いで、Rigor は `:unknown` を `:escaping` と同じく保守的に扱う。ZRuby はまだこれを持たず、そのために `Array#each` を含む関数全体が env 昇格の対象から外れている。Rigor 側の timing oracle（`effect-summaries.md` の 248 行目: 実インタプリタで、ブロックが呼び出しの後に走らないことを確かめる）は、ZRuby が「trusted builtins の注釈」に頼ろうとしている部分を実測で裏付ける手段なので、逆方向に参考になりうる。
4. **#24 のオーバーロード平坦化バグ。** `(Integer) -> String | (String) -> Integer` を `() -> Integer | String` に潰すと情報が失われる、という指摘は、Rigor の `sig-gen` や表示がオーバーロードをどう出すかの点検項目になる。ここでは確認していない（§5）。

### 4.6 まとめ（評価順）

| 評価 | 論文 | 一行理由 | Rigor の関係箇所 |
| --- | --- | --- | --- |
| 高 | P4 Bolz et al. 2013 | 同種コレクションの異種化はまれで早い、という定量的根拠 | ADR-135、ADR-4 Slice 5（`Tuple` / `HashShape` の射影） |
| 高 | P1 Wöß et al. 2014 | フィールドごとの単調に一般化する location 型と、構築経路（shape 経路）という軸 | ADR-58、`scope_indexer/class_ivar_index.rb` |
| 中 | P6 Braun et al. 2013 | 未完成の CFG で seal と trivial phi を使う合流規則。ヒープ状態にも同じ規則を使う先行例 | ADR-1 § "Fact Stability…"、ADR-135 |
| 中 | P3 Seaton 2015 | Ruby のメタプログラミングの実態と、値への特殊化 | ADR-0 § 3（プラグイン API） |
| 低 | P2 Daloze et al. 2016 | VM の並行安全性。Rigor の ownership はすでにより保守的 | `effect-summaries.md` の frame-owned |
| 低 | P5 Briggs et al. 1997 | 純粋呼び出しの記憶は ADR-1 の purity policy の範囲 | ADR-1 § "Purity policy" |
| 低 | P9、P10 | 支配木と分割型の値番号付け。Rigor は使わない | なし |
| 低 | P7、P8 | レジスタ割付 | なし |

## 5. 未確認事項 / 追跡候補

- **P5 の本文を読んでいない。** Wiley の有料ページで、Rice の著者稿を探していない。DVNT の Figure 4 の内容は ZRuby #17 の記述によるもの。
- **P9 の発行年と正式な掲載先。** 手元の PDF は Rice TR-06-33870 の版で、年の記載がない。一般に Software Practice & Experience（2001）として引かれることがあるが、Crossref では見つからず、確認できていない。
- **`src/frontend/function.zig` の 620 行目と 1358 行目にある "Cooper/Harvey/Kennedy's fourth rewrite"（`cleanPass`）の出典。** CFG の "Clean" パス（冗長な分岐の畳み込み、空ブロックの除去、ブロックの結合、分岐の引き上げ）を指すように読めるが、ZRuby は文献を示していない。Cooper & Torczon の *Engineering a Compiler* の Clean を指している可能性があるものの、未確認なので表には入れていない。
- **P3 のどの章が ivar の型付き格納を扱うか。** #14 は「論文と TruffleRuby のブログ記事が非公式に説明している」と書くだけ。目次で確認できたのは第 5 章（メタプログラミング）、第 6 章（デバッグ）、第 7 章（safepoint）、第 8 章（ネイティブ拡張）で、オブジェクトモデルの節は特定していない。
- **追加の追跡候補**（ZRuby は引用していない。P2 のアブストラクトと導入が引く文献）: Self の maps（P2 の本文では "SELF's maps [5]"）。hidden class の原典として、P1 と P2 の土台にあたる。書誌は確認していない。
- **Bolz の H1 と H2 を Ruby で測る。** Rigor の survey コーパスで、配列リテラル由来の `Tuple` が変更されて一般化される頻度や、`<<` で要素型が広がる頻度を数えれば、§4.2 の示唆を Ruby で検証できる。測定は本稿の範囲外。
- **ZRuby の `ReturnTable.get` と ADR-140 の挙動を、同じ入力で突き合わせる。** `Array#*`、`Integer#+` に `coerce` を持つ引数を渡す場合などを比べると、Rigor の pin（`spec/integration/overload_reach_pins_spec.rb`）の外部オラクルになりうる。手間がかかるので候補として挙げるにとどめる。
- PR 73 件は本文の URL だけを走査し、コミットメッセージとレビューコメントは見ていない。Issue のコメントは全件を読んだ。

## 6. 出典一覧

ZRuby（いずれも 2026-12-16 に取得。リポジトリは `3ef3627cc4e4` で読んだ）:

- README: <https://github.com/tenderlove/zruby/blob/3ef3627cc4e4ee36a1906f025940d052d4ae8fbd/README.md>
- Issue #13 <https://github.com/tenderlove/zruby/issues/13>、#14 <https://github.com/tenderlove/zruby/issues/14>、#15 <https://github.com/tenderlove/zruby/issues/15>、#16 <https://github.com/tenderlove/zruby/issues/16>、#17 <https://github.com/tenderlove/zruby/issues/17>、#22 <https://github.com/tenderlove/zruby/issues/22>、#24 <https://github.com/tenderlove/zruby/issues/24>、#25 <https://github.com/tenderlove/zruby/issues/25>、#26 <https://github.com/tenderlove/zruby/issues/26>
- ソース（`3ef3627cc4e4` の時点）: `src/frontend/type_lattice.zig`、`src/object.zig`、`src/shape.zig`、`src/frontend/memory_ssa.zig`、`src/frontend/heap_ssa.zig`、`src/frontend/dominators.zig`、`src/frontend/function.zig`、`src/frontend/scope.zig`、`src/backends/regalloc.zig`
- 同梱 PDF: `docs/pppj14-om.pdf`、`docs/2509136.2509531.pdf`、`docs/1772954.1772979.pdf`、`docs/p132-wimmer.pdf`

論文の一次記録:

- P1 <https://doi.org/10.1145/2647508.2647517>
- P2 <https://doi.org/10.1145/2983990.2984001>（著者稿 <https://kar.kent.ac.uk/63818/>）
- P3 <https://chrisseaton.com/phd/specialising-ruby.pdf>、<https://chrisseaton.com/phd/>
- P4 <https://doi.org/10.1145/2509136.2509531>（HTML 版 <https://tratt.net/laurie/research/pubs/html/bolz_diekmann_tratt__storage_strategies_for_collections_in_dynamically_typed_languages/>）
- P5 <https://doi.org/10.1002/(SICI)1097-024X(199706)27:6%3C701::AID-SPE104%3E3.0.CO;2-0>
- P6 <https://doi.org/10.1007/978-3-642-37051-9_6>（PDF <https://c9x.me/compile/bib/braun13cc.pdf>）
- P7 <https://doi.org/10.1145/1772954.1772979>
- P8 <https://doi.org/10.1145/1064979.1064998>
- P9 <https://c9x.me/compile/bib/quickdom.pdf>
- P10 <https://doi.org/10.1145/73560.73561>
- 書誌の照合: Crossref REST API <https://api.crossref.org/works/>

論文以外:

- V8: <https://v8.dev/blog/react-cliff>、<https://v8.dev/blog/fast-properties>

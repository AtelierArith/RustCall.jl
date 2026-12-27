<!-- Translation source: 960be32b16e7387ce39c1f3ca662c2e057d3b9c5; English counterpart: ../en/internals.md. -->
# [RustCall が Rust を呼ぶ仕組み](@id How-RustCall-Calls-Rust)

`rust"""` から機械語呼び出しまでの内部構造を、開発者向けに説明します。使い方は[チュートリアル](tutorial.md)を参照してください。ここではビルド時に内部関数の例も実行しますが、公開 API ではなく変更される場合があります。

## [仕組みの概要](@id The-mechanism-in-one-paragraph)

Rust を通常の共有ライブラリへコンパイルし、C ABI の `ccall` で呼びます。

1. Rust パーサーが項目ごとの C ラッパーと署名のマニフェストを生成します。
2. Julia が rustc / Cargo で cdylib を作ります。
3. dlopen し、マニフェストから Julia 関数を生成します。
4. dlsym のアドレスへ ccall し、パニックを確認します。

```
 rust"""…"""
     │
     │  macro-expansion time
     ▼
 rustcall-extract expand ──► expanded Rust source ─────────────┐
     │                                                         │
     └──► manifest (TOML) ──► Julia wrapper definitions        │
                                                               │
     ┌──────────────────────── run time ◄──────────────────────┘
     ▼
 rustc / cargo ──► libxxx.so ──► dlopen ──► handle + symbols registered in STATE

 add(1, 2)
     │  a call
     ▼
 CallTarget (function pointer, panic channel, …)
     ──► ccall(function pointer, …)
     ──► ccall(panic channel)   # did Rust panic?
```

## [2 つの入口の比較](@id Two-entry-points-side-by-side)

どちらも Rust のネイティブコードを Julia から利用する仕組みですが、処理を行う段階が異なります。

| | `rust"""`（`@rust_str`） | `@rust_crate` |
|---|---|---|
| 入力 | Rust のソース文字列 | Cargo ライブラリクレートのパス |
| Julia ラッパーの式を生成する時点 | マクロ展開時 | 展開された呼び出し式の評価時 |
| Rust ラッパーを生成する方法 | コンパイル前の `rustcall-extract expand` | Cargo ビルド中の `#[julia]` 手続きマクロ |
| Rust のビルド | `rustc`、依存があれば Cargo | Cargo |
| 依存関係 | `// cargo-deps:` または Cargo ドキュメントコメント | `Cargo.toml` と Cargo features |
| Julia の名前空間 | 呼び出し元に関数・型を定義 | 生成したモジュール（バインディング経由または名前付きサブモジュール） |
| 主な用途 | 実験、小さなカーネル、インラインのジェネリック具体化 | 既存の Rust ライブラリ、Rust を利用する Julia パッケージ |

例えばインライン形式では、呼び出し元のモジュールに Julia 関数を定義します。

```julia
using RustCall

rust"""
#[julia]
fn add(a: i32, b: i32) -> i32 {
    a + b
}
"""

add(10, 20) # 30
```

同じ関数を Cargo クレートで `#[julia]` により公開した場合（[外部クレートの手順](crate_bindings.md)を参照）、独立した名前空間から呼び出します。

```julia
using RustCall

const B = @rust_crate "./my_crate"
B.add(Int32(10), Int32(20)) # 30
```

通常の C ABI 経路では、両者は共通の FFI 型契約に合流します。Rust ソースを署名の情報源とし、
`rustcall_julia_core` が共通の Rust 側コード生成とマニフェストモデルを提供し、Julia が対応するラッパーを生成します。
利用者が手書きで `ccall` を用意する必要はありません。ただし、対応している公開対象のみがバインドされ、クレートの全 API が自動的に Julia API になるわけではありません。

## [手動で全体を動かす](@id The-whole-thing-by-hand)

REPL で段階的に実行できます。

**1：展開**。`expand_inline` が展開ソースとマニフェストを返します。

```@example internals
using RustCall, Libdl

code = """
#[julia]
fn add(a: i32, b: i32) -> i32 {
    a + b
}
"""

expanded = RustCall.expand_inline(code)
f = only(expanded.manifest["functions"])
f["name"], f["symbol"], f["return_type"], [(a["name"], a["rust_type"]) for a in f["args"]]
```

元の `add` に対して C シンボルは `rustcall_add` です。ラッパーが加わるので展開結果は長くなります。

```@example internals
count(==('\n'), code), count(==('\n'), expanded.source)
```

**2：コンパイル**。一時ファイルへ書き、`rustc --crate-type=cdylib -C opt-level=2 -C panic=unwind --target=<triple>` を実行します。

```@example internals
path = RustCall.compile_rust_to_shared_lib(RustCall.wrap_rust_code(expanded.source))
basename(path)
```

**3：読み込みと実行**。通常の Libdl と ccall を使います。

```@example internals
handle = Libdl.dlopen(path, Libdl.RTLD_LOCAL | Libdl.RTLD_NOW)
fptr   = Libdl.dlsym(handle, :rustcall_add)
ccall(fptr, Int32, (Int32, Int32), 10, 20)
```

**4：パニック確認**。`<symbol>_take_panic` が0ならパニックはありません。

```@example internals
channel = Libdl.dlsym(handle, :rustcall_add_take_panic)
ccall(channel, Csize_t, (Ptr{UInt8}, Csize_t), C_NULL, 0)
```

これが基本機構で、以降は安全性と自動化を加える部品です。

!!! warning "src 内では直接行わない"
    パッケージ内の dlopen / dlclose は `src/loading/loadpolicy.jl` だけに許可し、lint で検査します（[読み込みと生存期間](#Loading-and-lifetime)）。

## [構成要素](@id The-components)

### [Rust 側（deps）](@id Rust-side-(deps/))

Rust 構文はすべて [syn](https://docs.rs/syn) で解析します。Julia の src で正規表現解析をすると CI lint が失敗します。

| クレート | 種類 | 役割 |
|----------|------|------|
| rustcall_julia_core | ライブラリ | manifest、extract、codegen、expand、specialize、refusal |
| rustcall_extract | 実行ファイル | expand / manifest / wrap / specialize / specialize-many / schema-version の CLI |
| rustcall_julia_macros_impl | 手続きマクロ | 同じ codegen を使う属性 |
| rustcall_julia_macros | 通常ライブラリ | 属性の再公開と共有パニック状態 |
| rustcall_helpers | cdylib | RustBox / Rc / Arc / Vec のヘルパー |

`Pkg.build` は extractor と helper を作り、両方の配置・検索を共有の `src/native_layout.jl` が決めます。インラインは extractor がソースを展開し依存マクロ不要、クレートは Cargo 内で手続きマクロを実行します。どちらも同じ core の生成器・シンボル・マニフェストを使います。

### [Julia 側（src）](@id Julia-side-(src/))

全ファイルは単一の `RustCall` モジュールで、include 順が依存順です。

| ディレクトリ | 役割 | 主な入口 |
|--------------|------|----------|
| macros | マクロ・マニフェスト・生成・ジェネリクス | ruststr、rust_call_expansion、rustmacro、julia_functions、generics |
| build | コンパイラと Cargo | compiler、cargoproject、cargobuild、dependencies |
| artifacts | 識別とキャッシュ | artifact_id、cache |
| loading | 登録・置換・退役 | loadpolicy、hot_reload |
| ffi | 型契約と呼び出し | ffi_contract、codegen、structs、types、memory |
| crate_bindings | 外部クレート | scan_crate、generate_bindings、2つの生成器 |
| pyo3 | Python 拡張 | [PyO3](pyo3.md) |

## [インラインブロックの流れ](@id Life-of-a-rust"""-block)

展開時と実行時を分けます。

Julia の非標準文字列リテラル（non-standard string literal）が入口です。
`rust"..."` や `rust"""..."""` は、文字列の内容を引数とする `@rust_str` マクロの呼び出しとして解釈されます。
Rust のインタプリタでも、LLVM IR を直接埋め込む仕組みでもありません。
次のように、展開されたブロックを評価せずに Julia の式を確認できます。

```julia
using RustCall

expr = @macroexpand rust"""
#[julia]
fn add(a: i32, b: i32) -> i32 {
    a + b
}
"""
Base.remove_linenums!(expr)
```

マクロ展開時には extractor の実行やコンパイラ構成の調査が行われますが、ブロック自体の共有ライブラリはまだビルドしません。
返される式にコンパイル・ロード処理と Julia 関数の定義が含まれています。

### [マクロ展開時](@id At-macro-expansion-time)

Julia の解析・lowering 時に、cfg と既定コンパイラ設定を捕捉し、extractor の `expand --manifest ... --cfg-file ...` を実行します。TOML マニフェストの版を検査し、`(source,cfg)` で結果をメモ化します。`manifest_function_signatures` / `manifest_struct_infos` が型情報を作り、`_inline_wrapper_exprs` が関数・構造体・生成・メソッド・プロパティの式を返します。

```julia
lib_name = RustCall._compile_and_load_rust(code, file, line; cfg_text, compiler_target, compiler_level, cargo_env)
RustCall._record_module_block!(@__MODULE__, lib_name, RustBlockSnapshot(...), ["rustcall_add"])
function add(a, b) ... end        # the generated wrappers
lib_name
```

Julia 関数の定義式は展開時に生成し、返されたブロックの評価時に定義します。呼び出し元のプリコンパイルに含めることができ、ライブラリはブロック実行時にビルドまたは再利用します。

### [実行時](@id At-run-time)

`_compile_and_load_rust` は展開結果を取得し、`_rustc_block_identity` → `generate_cache_key` → `artifact_key` から名前 `rust_<16桁>` を決めます。既に読み込み済みならメタデータを再登録、なければディスクキャッシュ、それもなければ rustc でビルドして保存します。

登録は `_register_manifest` → `load_artifact!` で、ハンドルとシンボル・戻り値情報を一度に公開します。`cargo-deps` または Cargo ドキュメントコメント付きは一時プロジェクト、依存集合の保存済み lockfile、`cargo build --release --locked` を使い、`rust_cargo_<16桁>` になります。

### [成果物の識別](@id Artifact-identity)

`ArtifactId` が展開ソース、ターゲット・最適化、cfg、依存・lockfile、追跡環境、実コンパイラ、extractor / 生成クレートの指紋を記録し、SHA-256 が `artifact_key` です。ファイル・検索は完全なキー、表示名だけ `artifact_short_id` を使います。計算の一元化は lint で検査します。保存先は Scratch.jl です。

```@example internals
RustCall.get_cache_dir()
```

rustc 成果物とチェックサム、`metadata/`、Cargo 用の `cargo/` を置きます。

### [モジュール別の記録とプリコンパイル](@id Per-module-records-and-precompilation)

`_record_module_block!` が所属ブロックと公開シンボルを記録し、同名関数を持つ別モジュールの呼び出しを分離します。ハンドル自体はプリコンパイルできませんが、不変の `RustBlockSnapshot`（ソース・cfg・設定）を保存します。新しいプロセスの初回呼び出しは `_resolve_lib` → `ensure_loaded` でキャッシュから復元します。

## [extractor の生成物](@id What-the-extractor-generates)

元の関数を保持し、隣に次を追加します。実物は `expanded.source` で確認できます。

```rust
fn add(a: i32, b: i32) -> i32 {          // 1. the user's function, as written
    a + b
}

thread_local! {                           // 2. the panic channel: a per-thread slot
    static __RUSTCALL_PANIC_RUSTCALL_ADD: RefCell<Option<String>> = RefCell::new(None);
}
#[no_mangle]
pub extern "C" fn rustcall_add_take_panic(out: *mut u8, cap: usize) -> usize {
    /* report the stored message's length, or copy it into `out` and clear the slot */
}

#[no_mangle]                              // 3. the C-ABI wrapper
pub extern "C" fn rustcall_add(a: i32, b: i32) -> MaybeUninit<i32> {
    let _rustcall_boundary = crate::__RustCallBoundary::enter();
    match std::panic::catch_unwind(AssertUnwindSafe(|| MaybeUninit::new(add(a, b)))) {
        Ok(value) => value,
        Err(payload) => {
            /* store "add panicked: <message>" in the thread-local slot */
            MaybeUninit::zeroed()
        }
    }
}
```

属性は追加的で、シンボルは `codegen::symbol_stem` に一元化します。ルートは `rustcall_add`、モジュール内は `rustcall_a__add` などで、Julia は `symbol` / `ffi_name` を読み、独自に再構成しません。パニックは境界で捕捉し、同じ ABI の `MaybeUninit<T>` を番兵にします。unwind を固定し、ファイル末尾のフックを dlopen 直後に導入して処理済み診断を抑制します。

### [マニフェスト](@id The-manifest)

```@example internals
filter(kv -> first(kv) in ("name", "symbol", "attribute", "exported", "return_type",
                           "return_kind", "is_generic", "module_path", "skip_reason"), f)
```

`attribute` は注釈付きと手書き公開（`none`）、`return_kind` は plain / unit / result / option 等、`skip_reason` は Rust 生成器の拒否を示します。Julia と Rust のラッパーは同じ生成元の署名を使います。識別子はパッケージの MAJOR.MINOR で、異なる minor は拒否します。

## [Julia の生成物](@id What-Julia-generates)

```julia
function add(a, b)
    target = RustCall.cached_call_target(CACHE, @__MODULE__, "rustcall_add")
    RustCall.guard_rust_panic_ptr(
        RustCall.call_rust_function(target.func_ptr, Int32, Base.Int32(a), Base.Int32(b)),
        target.channel, "add")
end
```

`CACHE` は本体へ埋め込む `CallTargetCache` です。`@macroexpand` で確認できます。

### [関数の場所：cached_call_target と resolve_call_target](@id cached_call_target-/-resolve_call_target:-where-is-the-function?)

```@example internals
module Demo
using RustCall
lib = rust"""
#[julia]
fn add(a: i32, b: i32) -> i32 {
    a + b
}
"""
end

target = RustCall.resolve_call_target(Demo.lib, "rustcall_add")
(lib = target.lib_name, generation = target.generation, alive = target.alive[],
 return_type = target.return_type, has_channel = target.channel != C_NULL)
```

`CallTarget` はポインタ、チャネル、任意の解放関数、ハンドル、生存フラグ、戻り値型を**同じ世代**から1回のロック内で取得します。未解決シンボルだけ取得済みハンドルからロック外で解決し、イメージ別に保存します。別々に検索すると再読み込みを挟んで世代が混ざるため、4つの専用経路以外の取得は lint で拒否します。

高価な解決を毎回行わず、次の条件中は再利用します。

```@example internals
RustCall.artifact_epoch()
```

全状態更新で変わる `ARTIFACT_EPOCH` が同じであり、プロセスごとに新しく作る `SESSION_TOKEN` も同一であることです。後者でプリコンパイルに残った別プロセスのポインタを無効化します。高速経路は原子的読取と比較だけです。

### [call_rust_function と ccall](@id call_rust_function:-the-ccall)

生成関数が具体的な引数・戻り値型に対するリテラル ccall 式を作ります。

```@example internals
RustCall.call_rust_function(target.func_ptr, Int32, Int32(1), Int32(2))
```

値渡しの構造体は `ffi_check_by_value_signature` が明示登録を要求します。

### [パニックの確認](@id guard_rust_panic_ptr:-did-Rust-panic?)

`guard_rust_panic_ptr` は直後に捕捉チャネルを読みます。非ゼロなら番兵を復号せず `RustPanicError` にします。チャネルはスレッドローカルなので、Rust 呼び出しとチャネル読み取りの間にロック・ログ・I/O など**yield し得る処理を置きません**。チャネルは事前に取得します。

## [名前による rust 呼び出し](@id @rust:-calling-a-symbol-by-name)

`src/macros/rust_call_expansion.jl` は `@rust f(args...)::T` を、
`src/macros/rustmacro.jl` にある次の関数の呼び出しへ展開します。

```julia
RustCall._rust_call_typed_cached(CACHE, @__MODULE__, "", "f", T, args...)
```

注釈なしは `_rust_call_dynamic_cached` ですが、スナップショットは共通です。名前は呼び出し元のブロック（通常・ジェネリクス）を先に、次いで他ライブラリを検索し、曖昧なら拒否します。注釈は既知の戻り値と照合し、注釈なしは動的ディスパッチになります。手書き C 公開はチャネルが null で、パニックは異常終了します。

## [スカラー以外の受け渡し](@id Beyond-scalars:-how-each-kind-of-value-crosses)

型契約が C 互換表現へ変換します。未知の型は推測しません。

| Rust | C 表現 | 処理 |
|------|--------|------|
| 数値・bool | 値 | char は UInt32 と相互変換 |
| &str 引数 | ptr,len | UTF-8 を検査し Julia 値を GC 保護 |
| String 戻り値 | ptr,len,cap 集成型 | Julia へコピー後、同じライブラリで解放 |
| 数値スライス | ptr,len | 型・連続性・可変重複を検査 |
| Result/Option | repr(C) のタグ付き集成型 | Julia の RustResult / RustOption へ |
| 構造体 | 不透明ポインタ | 下記 |
| C 関数ポインタ | 関数アドレス | 下記 |

### [構造体はハンドル](@id Structs-are-handles)

コンストラクタが `Box::new` / `Box::into_raw` で生成し、`Counter_free` が戻して破棄します。

```julia
mutable struct Counter
    ptr::Ptr{Cvoid}                 # the Rust value
    lib_name::String
    free_ptr::Ptr{Cvoid}            # address of Counter_free, captured at construction
    alive::Base.RefValue{Bool}      # liveness flag of the library that allocated it
    free_channel::Ptr{Cvoid}        # panic channel of the destructor
end
```

メソッドはポインタを先頭に渡し、フィールドは Rust アクセサーを呼びます。`finalize_rust_object!` は生成時に捕捉した `free_ptr` / `alive` / `free_channel` のみを使い、ロック・検索・ログをせず、先に null 化し、閉じたイメージは呼びません。生成と解放が同じイメージであることを保証し、`test_finalizers` が検査します。

### [コールバック](@id Callbacks)

全環境で使えないクロージャ版 cfunction の代わりに、タスクローカルの `CallbackFrame` と固定 `CallbackSlot{k,R}` を使います。Julia 例外を保存しゼロを返して、Rust から戻った後に再送出します（[詳細](callbacks.md)）。

### [ジェネリクス](@id Generics)

マニフェストの `is_generic` をソースとして登録し、初回の引数型から推論、AST の特殊化、別ライブラリのビルド・保存・読み込みを行います。構造体の全メンバーは1つにまとめます（[詳細](generics.md)）。

## [外部クレートのバインド](@id @rust_crate:-binding-a-crate)

`generate_bindings` が、環境スナップショット、モジュール走査と実 cfg 再走査、直接 cdylib または依存するラッパーのビルド、Julia モジュール生成を行います。式の生成器（`@rust_crate`）とソース生成器（保存ファイル）は、配置・フィールド・ペイロード計画を共有し同等に保ちます。

### [マクロから Julia モジュールまで](@id From-the-macro-to-a-module)

マクロそのものは小さな実装です。`@rust_str` と異なり、マクロ展開時には Rust ソースを走査しません。
オプションを処理し、呼び出し元のモジュール（`__module__`）を渡す `load_crate_bindings` の呼び出し式を生成します。
既定のオプションでは、概ね次のコードに相当します（既定値を省略）。

```julia
RustCall.load_crate_bindings("./my_crate"; target_module = @__MODULE__)
```

この式が評価されると、通常の C ABI 経路では次の処理を行います。

```text
@rust_crate path
    │  macro expansion: emit a call
    ▼
load_crate_bindings(path; ...)
    │  evaluation
    ▼
generate_bindings
    ├── scan_crate → rustcall-extract manifest → TOML → CrateInfo
    ├── resolve actual build configuration and rescan
    ├── compute_crate_hash → cached library?
    │       ├── yes → reuse
    │       └── no  → cdylib already declared?
    │                  ├── yes → cargo build (original crate)
    │                  └── no  → generate wrapper crate → cargo build
    └── emit_crate_module → Julia module Expr
             │
             ▼
        Core.eval → module __init__ → load_artifact!
             │
             ▼
        CrateBindings(module_ref)
```

最初の走査では Cargo features を厳密に決定しません。その後、`features`、`default_features`、
ターゲット条件、プロファイルを含む実際のビルド構成を使って再走査します。
これにより、Rust 側で無効化されたシンボルを Julia 側から参照することを防ぎます。

### [Cargo のビルド経路が 2 種類ある理由](@id Why-two-Cargo-build-paths?)

`Cargo.toml` に `cdylib` が指定されている場合は、元のクレートを自身の Cargo プロファイルでビルドします。
指定されていなければ、`create_wrapper_crate` が元のクレートを path dependency として参照する一時 Cargo プロジェクトを生成します。
生成されるマニフェストを簡略化すると次のようになります。

```toml
[package]
name = "my_crate_julia_wrapper"
version = "0.1.0"
edition = "2021"

[lib]
crate-type = ["cdylib"]

[dependencies]
my_crate = { path = "/path/to/my_crate" }
rustcall_julia_macros = { path = "/path/to/RustCall.jl/deps/rustcall_julia_macros" }

[profile.release]
opt-level = 3
lto = true
panic = "unwind"
```

この経路では、要求された features を依存クレートの項目に設定します。
元のクレートも同一のソースにある互換性のある `#[julia]` ランタイムを使用する必要があります。
C ABI の公開関数は元のクレートの手続きマクロが生成するため、ラッパークレートが同じシンボルを二重に定義する必要はありません。
ビルドした共有ライブラリは一時プロジェクトを削除する前に、その外に保存します。

走査と手続きマクロは、シンボル命名規則を含む共通の Rust コード生成基盤を利用します。
例えば対応する公開対象 `a::run` は Julia 側で `B.a.run(...)` というサブモジュールに対応し、
公開シンボルにもモジュール名が含まれます。

PyO3 のみを公開しているクレートには、別途ラッパーと Python host の経路があります。
後者はこの C ABI 経路ではなく、PythonCall を介して Python インタプリタを使用します。
詳しくは [PyO3 クレート](pyo3.md)を参照してください。

```julia
const var"#TC#fn#rustcall_add" = RustCall.CrateTargetCache()
function add(a, b)
    func_ptr, panic_channel = _call_target(var"#TC#fn#rustcall_add", "rustcall_add")
    _guard_panic(RustCall.call_rust_function(func_ptr, Int32, Int32(a), Int32(b)),
                 panic_channel, "add")
end
```

モジュールの `__init__` が専用コピーを開き、原子的な `_LIB_GEN` の1記録（ハンドル・生存フラグ・世代）を読みます。保存ソースにオブジェクトを埋め込めないためキャッシュは名前付き const です。`#` や `′` を含む Rust から作れない名前で、利用者の公開名との衝突を防ぎます。

### [World Age と直接呼び出し](@id World-age-and-direct-calls)

式の生成器は `Expr(:module, ...)` を構築し、`_instantiate_runtime_bindings` が `Core.eval` で評価します。
`@rust_crate` の戻り値はモジュール自体ではなく、`module_ref::Module` を保持する `CrateBindings` です。
このオブジェクトのプロパティとして取得した関数は、呼び出し可能な `CrateBindingMember` で表現されます。

Julia では動的に定義したメソッドの World Age が、バインディングを要求した実行中の関数より新しいことがあります。
例えば次のような呼び出しです。

```julia
function run_add(crate_path)
    B = @rust_crate crate_path
    B.add(Int32(1), Int32(2))
end
```

通常の関数呼び出しでは、プロキシが `Base.invokelatest` を利用してこれに対応します。

```text
B.add(a, b)
    → getproperty(B, :add)
    → CrateBindingMember
    → Base.invokelatest(generated_add, ...)
    → generated Julia wrapper
    → cached C-ABI call target → ccall
    → panic check
```

実際のプロキシは必要に応じて引数のラッパーを外し、返されたオブジェクトをラップします。
`invokelatest` は動的ロードに便利ですが、呼び出し先の型推論を制限し、オーバーヘッドが生じることがあります。
数値計算カーネルを繰り返し呼ぶ場合は、モジュールのトップレベルで名前付きサブモジュールを定義します。

```julia
module MyPackage
using RustCall

@rust_crate joinpath(@__DIR__, "..", "deps", "my_crate") submodule="Bindings"
using .Bindings: add

export add
end
```

| バインディング定義後の呼び出し方法 | 各関数呼び出しでのプロキシ／`invokelatest` |
|---|---|
| `B.add(a, b)`（戻り値のバインディングオブジェクト） | あり |
| `Bindings.add(a, b)`（名前付きモジュール） | なし |
| `add(a, b)`（インポート済み関数） | なし |

直接呼び出す場合も、生成されたラッパーによる ABI 変換、キャッシュされた呼び出し先の取得、panic の確認は行われます。
どちらもオーバーヘッドがゼロとは限らないため、実際のワークロードで測定してください。

`name="Bindings"` は生成するモジュールの名前だけを指定し、`submodule="Bindings"` は呼び出し元にそのモジュールを可視な名前で定義します。
後者では戻り値をサブモジュールと同じ名前に代入しないでください。
プリコンパイル時には、可視・不可視のいずれの形式でも呼び出し元のモジュールツリーに属するため、Julia が定義を保存できます。
ネイティブハンドルは保存されず、ロード時の `__init__` が専用の世代コピーを開きます。
`include_dependency` によってクレートの入力ファイルと永続ライブラリを追跡し、プリコンパイルの無効化に利用します。
詳しくは [プリコンパイル](precompilation.md)を参照してください。

### [中間表現の確認](@id Inspecting-the-intermediate-representations)

各段階を REPL から個別に確認することもできます。
`Cargo.toml` と対応する `#[julia]` 項目を持つクレートを用意してください。

```julia
using RustCall

@macroexpand @rust_crate "./my_crate"

info = RustCall.scan_crate("./my_crate")
info.julia_functions
info.julia_structs

# This step may build the crate.
expr = RustCall.generate_bindings("./my_crate")
Base.remove_linenums!(expr)

# Persist the corresponding bindings as Julia source instead.
RustCall.write_bindings_to_file(
    "./my_crate",
    "./MyCrateBindings.jl";
    output_module_name = "MyCrate",
)
```

実装は `src/crate_bindings/crate_runtime.jl`（マクロ、モジュール評価、プロキシ）、
`crate_scan.jl`（マニフェスト走査、ラッパープロジェクト）、
`crate_build.jl`（ビルド、キャッシュ）、`crate_module_expr.jl`（モジュール式、初期化）、
`crate_wrappers_expr.jl`（FFI ラッパー）、`crate_write.jl` / `crate_module_source.jl`（ファイルへのバインディング出力）に分かれています。

## [読み込みと生存期間](@id Loading-and-lifetime)

全ライブラリを `LoadPolicy` 付きの `load_artifact!` に通します。

```@example internals
RustCall.inline_rustc_policy()
```

dl開閉はロック外、ハンドル・キャッシュ・対応・型・生存フラグの公開は1つのロック内です。RTLD_LOCAL でハンドルごとに検索します。置換では旧イメージを退役させ、実行中のコードやデストラクタを保持します。全名・全オブジェクトがイメージごとに1つの生存フラグを共有し、明示 close だけで無効化します。各登録の世代を CallTarget が保持し、再読み込みは1トランザクションで公開します。

## [状態とスレッド](@id State-and-threads)

```julia
const STATE = Base.Lockable(RustCallState(Dict{Symbol, Any}()))
```

旧レジストリ名は `StateView`、`REGISTRY_LOCK` は STATE のロックです。ロックはメモリ内更新だけに使い、ユーザーコード、コンパイル、dlopen / dlsym / dlclose、Rust 呼び出しの間は保持しません。全更新は `_state_mutate_storage!` を通り epoch を増やします。`test_state` が外部の可変レジストリ追加を防ぎます（[詳細](panics.md)）。

## [ヘルパーライブラリ](@id The-helper-library)

RustBox / Rc / Arc / Vec は `rustcall_helpers` の具体型別 C 関数で実装します。Pkg.build が作り、`__init__` が同じロード経路で開き、memory.jl がシンボルを選びます。欠けてもパッケージは読めますが、これらの型は使えません。

## [内部設計における多重ディスパッチ](@id Multiple-dispatch-in-the-internal-design)

Julia 側の実装では、以前は複数の `if` / `elseif`、ABI を表す文字列、
真偽値や位置依存のタプルで処理していた判断を型で表現します。
基本方針は **境界で分類し、分類した表現の型に基づいてディスパッチする**
ことです。マニフェスト、`FFIContract`、`LoadPolicy` は従来の表現を
維持し、内部の型がその処理方法を表します。

これは利用者が `@rust` で関数を呼ぶときの Julia 引数の型による
ディスパッチとは別の仕組みです。以下の多くはラッパーの式を生成する
段階で行われ、生成された Rust 呼び出しのたびに行われるわけではありません。
内部型やアンダースコアで始まるメソッドは実装詳細であり、拡張用 API や
生成 ABI の保証ではありません。

### [所有権管理と破棄](@id Ownership-and-destruction)

`src/ffi/types.jl` の型階層は、ヘルパーライブラリに支えられた所有権
ラッパーが共通して持つ操作を表します。

```text
AbstractRustOwned{T}
├── AbstractRustSmartPtr{T}
│   ├── RustBox{T}
│   └── AbstractRustRefCounted{T}
│       ├── RustRc{T}
│       └── RustArc{T}
└── RustVec{T}
```

`RustPtr` と `RustRef` はこの所有権型階層には含まれません。
`Base.cconvert`、`Base.unsafe_convert`、`is_valid`、`is_dropped` は
`AbstractRustOwned` 上のメソッドを共有します。`src/ffi/memory.jl` の
`drop!` は4種類の所有権ラッパーで生存期間の処理を共有し、
`_create_smart_ptr` はスマートポインタに、`clone` は参照カウント型
だけに適用されます。従来の `create_rust_*` / `drop_rust_*` も
対応する共通処理に委譲します。

たとえばベクトルのデストラクタと単一ポインタを所有する型のデストラクタは
同じ C ABI では呼べません。条件分岐で判断するなら、概念的には次のように
なります（旧ソースの逐語的な引用ではありません）。

```julia
if x isa RustVec
    # Pass the complete (ptr, len, cap) aggregate.
else
    # Pass one pointer.
end
```

現在はこの違いを2つのメソッドで表現します
（`src/ffi/memory.jl` より）。

```julia
_ccall_ownership_drop(x::AbstractRustSmartPtr, fn_ptr::Ptr{Cvoid}) =
    ccall(fn_ptr, Cvoid, (Ptr{Cvoid},), x.ptr)

_ccall_ownership_drop(x::RustVec, fn_ptr::Ptr{Cvoid}) =
    ccall(fn_ptr, Cvoid, (CRustVec,), CRustVec(x.ptr, x.len, x.cap))
```

`drop!` の呼び出し側で ABI を選択する必要はありません。共通の
生存期間管理ではロックとアトミックな破棄権の取得により明示的な破棄と
GC ファイナライザを調停し、必要に応じてデストラクタを選択したり、
破棄を遅延したりします。具体的な所有権型がデストラクタのシンボルと
引数レイアウトを決め、ベクトルを遅延破棄するときには長さと容量も保持します。
生存期間の処理を集約することで、特定の型だけ二重破棄対策を忘れる危険が
減ります。ただし型階層だけで任意のポインタの有効性、ライブラリがまだ
ロードされていること、Rust 値への並行アクセスの安全性までは保証できません。
これらは別途、生存期間管理と FFI の処理で守る不変条件です。

### [引数 ABI の分類と計画](@id Argument-ABI-classification-and-planning)

`src/macros/julia_functions.jl` はマニフェスト引数の分類と、
実際に ABI をまたぐ呼び出しの計画を分離します。

```text
AbstractArgABI
├── _ByValueArgABI
├── _PassthroughArgABI
├── _StringArgABI
├── _OptionStrArgABI
├── _OptionScalarArgABI
├── _SliceArgABI
├── _CallbackArgABI
├── _HandleArgABI
├── _MissingHandleArgABI
├── _UnresolvedBorrowArgABI
└── _UnresolvedOptionalHandleArgABI
```

`_classify_arg_abi` は Rust 型、ABI の文字列とメタデータから具体的な spec
（処理仕様を表す内部値）を作ります。`_string_arg_plan` は引数を順に分類し、
`_plan_arg!(state::_ArgPlanState, spec, ...)` を呼びます。各 spec のメソッドは
束縛、C ABI の呼び出し引数、GC から保護する値、コールバックの
トランポリン、借用情報などを必要に応じて計画に追加します。
たとえば `_SliceArgABI` は要素型、長さの型、可変・オプショナルの
情報を持ち、ポインタと長さ、オプショナルならさらに有無のタグを
渡す式を生成します。`_HandleArgABI` は構造体ハンドルの借用を計画し、
未解決または欠落した借用メタデータは専用の拒否・診断処理に進みます。
続いて `_emit_borrow_checks!` が引数間の検査（可変借用の重複や、
異なるライブラリイメージ由来のハンドルなど）を生成します。
個々の引数だけを見ても別の引数やレシーバとのエイリアスは検出できないため、
この処理を共有するのが重要です。

従来は計画処理が ABI 文字列を繰り返し検査し、`_uses_string_ffi` も別の
ABI ホワイトリストを管理していました。現在は引数に関する判定を
次のメソッドに委ねています。

```julia
_arg_needs_preserving_wrapper(::AbstractArgABI) = true
_arg_needs_preserving_wrapper(::_ByValueArgABI) = false
_arg_needs_preserving_wrapper(::_PassthroughArgABI) = false
```

Rust ライブラリをコンパイルせずに判断を確認できます。

```julia
using RustCall

a = RustCall._classify_arg_abi("i32", "")
b = RustCall._classify_arg_abi("&[f64]", "slice";
                              slice_element = "f64", slice_length = "usize")
typeof(a)                                   # RustCall._ByValueArgABI
typeof(b)                                   # RustCall._SliceArgABI
RustCall._arg_needs_preserving_wrapper(a)    # false
RustCall._arg_needs_preserving_wrapper(b)    # true
```

新しい spec は、特別に除外しなければ GC 保護を伴うラッパー側に進みます。
これは保守的なラッパー選択規則であり、新しい spec の実装やサポートが
自動的に完成するという意味ではありません。計画処理は正しい変換、
`GC.@preserve` の保護対象と検査を生成する必要があります。
引数の計画・診断の左から右への順序も維持しています。なお passthrough
への分類は未知の ABI の安全性を認定するものではありません。

### [ラッパー生成の2つの軸](@id Two-axes-of-wrapper-generation)

コード生成は出力先と戻り値の変換方法という独立した軸で変わります。
`src/ffi/by_value.jl` では2つの型階層を定義しています。

```text
AbstractEmitTarget            AbstractReturnSpec
├── InlineEmitTarget          ├── _PlainReturnSpec
└── CrateEmitTarget           ├── _PreservingReturnSpec
                              ├── _OwnedStringReturnSpec
                              ├── _BorrowedStringReturnSpec
                              ├── _OwnedVecReturnSpec
                              ├── _ResultReturnSpec
                              ├── _PyResultReturnSpec
                              ├── _OptionReturnSpec
                              ├── _BoxedStructReturnSpec
                              └── _BoxedResultReturnSpec
```

さらに `src/crate_bindings/crate_wrappers_expr.jl` ではベクトルの
フィールド書き込み用に `_VecWriteFieldSpec <: AbstractReturnSpec` が
定義されています。これらは変換・フィールド生成方式の分類であり、
Rust や Julia の利用者向けの型そのものではありません。一部は解放用
シンボルなどのデータを持ち、出力先と spec の全組合せがサポートされる
わけでもありません。

従来は共通ヘルパー内で `inline::Bool` により出力先ごとの詳細を
切り替え、戻り値の種別や FFI 契約の条件分岐でラッパーを選択していました。
既存の入口は分類してメソッドに委譲するようになりました。
`_emit_target` は真偽値を変換し、`_classify_function_return` は外側の
ラッパー生成方式を、`_classify_contract_return` は保護付きラッパー内部や
フィールドアクセスの契約に応じた変換方法を選びます。

| 操作 | ディスパッチによる区別 |
|------|------------------------|
| `_emit_function_wrapper` | インライン／クレートと plain／preserving／`Result`／`Option`（クレートでは `PyResult` も） |
| `_emit_preserving_call` | 同じ2種類の出力先と所有権付き文字列／借用文字列／一般の戻り値 |
| `_construct_adopted_owner` | インラインの所有権ラッパーのコンストラクタにはライブラリ名が含まれるが、クレート側では不要 |
| `_emit_crate_field_read` / `_emit_crate_field_write` | 戻り値／フィールドの spec に応じた変換 |

たとえば Rust が所有する文字列の契約を分類し、出力先ごとの処理も確認できます。

```julia
using RustCall

c = RustCall.ffi_return_contract("String"; abi = "string", owner = "greet")
spec = RustCall._classify_contract_return(c)
typeof(spec)       # RustCall._OwnedStringReturnSpec
spec.free_symbol   # "greet_free_rust_string"

scope = ["nested", "mod"]
RustCall._emit_handle_scope(RustCall.InlineEmitTarget(), scope) # nothing
RustCall._emit_handle_scope(RustCall.CrateEmitTarget(), scope)  # ["nested", "mod"]
```

`_emit_preserving_call` では所有権付き文字列の場合は `CRustString`
による呼び出しと対応する解放処理が生成され、借用文字列の場合は
`CRustStr` で受け取り Rust 側の割り当てを解放しません。
インラインとクレートのメソッドは異なる方法で呼び出し先を取得しますが、
所有権付きの値の解放関数ポインタは生成元と同じライブラリイメージから
取得しなければならず、後から名前で検索することはできません。
同様に `_adopt_owned_return` は null ポインタや所有権の引き継ぎ失敗時の
処理を共有し、`_construct_adopted_owner` でコンストラクタの形を選びます。
この分類によって生成されるバインディングの公開インターフェースや
公開シグネチャを変更してはいません。

### [メソッドとフィールドアクセス](@id Methods-and-field-accessors)

メソッドにはレシーバというもう1つの独立した軸があります。

```text
AbstractMethodReceiver              AbstractInlineFieldSpec
├── _ConstructorReceiver            ├── _InlinePlainField
├── _StaticReceiver                 ├── _InlineOwnedStringField
└── _InstanceReceiver               └── _InlineBorrowedStringField
```

`_classify_method_receiver` はコンストラクタ・静的・インスタンスメソッドを
区別します。`_classify_method_return`（およびインライン用の分類関数）は
ボックス化された `Self` や、成功値がボックス化された
`Result<Self, E>` も含めた戻り値の spec を選びます。クレート側では
`_emit_crate_method_definition` がレシーバに、
`_emit_crate_method_body` が戻り値の spec に基づいてディスパッチします。
`_method_payload_plan` と `_payload_decode_expr` は `Result` と
`Option` を区別し、`_classify_payload_return` はその他のペイロード種別を
拒否します。`src/ffi/structs.jl` のインラインメソッド生成と
`_inline_method_payload_wrapper` も同じレシーバ・戻り値の分類を使い、
インスタンスメソッドの本体に定数 true/false のレシーバ分岐を生成しません。

従来のインラインフィールドアクセスでは、生成されるプロパティメソッドが
タグ付きタプル（getter、種別、解放シンボル、Julia 型）を解釈していました。
現在は `_inline_field_spec` が具体的な spec を構築し、
`Base.getproperty` と `Base.setproperty!` は対象フィールドの操作を
`_read_inline_field` と `_write_inline_field!` に委譲します。
たとえば `_InlineOwnedStringField` の読み出しはレシーバを GC から
保護して getter と解放シンボルを使い、`_InlinePlainField` では
通常の呼び出し・型変換を選びます。アクセス可能性と生存期間の検査、
パニック処理や GC 保護は依然として必要です。ディスパッチは処理経路を
選ぶのであって、任意のフィールドへの読み書きを許可するものではありません。

### [FFI 契約・ロード・状態管理](@id Contract-loading-and-state-decisions)

同じ方針はラッパー生成の下位層や、それを取り巻く処理にも適用されています。

| ソース | 型階層と責務 |
|--------|--------------|
| `src/ffi/ffi_contract.jl` | `AbstractFFIABIKind`（例：`_PtrLenABI`、`_PtrLenCapABI`）、`AbstractFFIDirection`（引数／戻り値）、`AbstractFFIStrictMode`（error／warn／none）：スロット、構造体レイアウト、所有権、解放、未対応戻り値の扱いを選択し、Symbol ベースの入口も維持。 |
| `src/loading/policy_types.jl`、`loadpolicy.jl` | `AbstractPanicStrategy`、`AbstractArtifactRegistry`、`AbstractRegistrationMode`：`LoadPolicy` の Symbol を分類し、パニック設定と登録／置換処理を選択。既存のポリシーのフィールドは変更しない。 |
| `src/loading/state_filter.jl` | `AbstractStateFilterWatch` と `_VectorFilterWatch`、`_DictFilterWatch`、`_SetFilterWatch`：`kind::Symbol` を検査する代わりに変更監視、例外時の復旧、フィルタで除外された要素の処理を選択。 |

契約層で2引数の型による多重ディスパッチが実際に用いられる例が
`_ffi_ownership_for` です。ポインタと長さを引数として渡す場合は Julia
側の所有、戻り値の場合は借用となり、ポインタ・長さ・容量の戻り値は
Rust 側の所有となります。

```julia
using RustCall

RustCall._ffi_ownership_for(:ptr_len, :argument)     # :owned_by_julia
RustCall._ffi_ownership_for(:ptr_len, :return)       # :borrowed
RustCall._ffi_ownership_for(:ptr_len_cap, :return)   # :owned_by_rust
```

Symbol を取るメソッドが2軸を分類して型付きのメソッドに委譲します。
これによりマニフェストの形式を変えずに所有権規則を明示できます。
ロード時にはパニックの設定が不明なクレートについて
`must_assume_unwind` が保守的に判断し、登録処理のディスパッチは
前述のロックやライブラリイメージの生存期間に関する不変条件を維持します。

### [保守とテスト](@id Maintaining-and-testing-the-dispatch-layer)

利点は変更範囲の局所化です。新しい変換方式は複数の生成器に同じ条件分岐を
追記するのではなく、分類箇所と関連メソッドを変更します。
共通のデフォルト、具体型用メソッド、境界チェックは一体としてレビューする
必要があります。多重ディスパッチは網羅的なパターンマッチや Rust の
借用チェッカーではありません。メソッド不足、曖昧性、誤ったメタデータ、
不正な `ccall` のシグネチャはエラーや未定義動作を招き得ます。

ABI、戻り値、出力先の小さな非パラメトリックな spec を採用することで、
マニフェスト内の文字列、シンボル、真偽値の組合せをすべて型パラメータに
する設計を避けています。ディスパッチは型推論や特殊化を助けることが
ありますが、特殊化の増加はコンパイル時間やコードサイズの増加にも
つながります。このリファクタリングだけで高速化が実測されたとは
いえません。状態監視の処理ではコンテナ値に対する `@nospecialize` も
維持されています。生成時の判断と頻繁に実行される呼び出し経路は
区別し、変更時には初回呼び出し遅延と定常時の性能の両方を測定してください。

関連する回帰テストは `test/test_ownership.jl`、
`test/test_arg_abi_dispatch.jl`、`test/test_emit_target_return_dispatch.jl`、
`test/test_method_wrapper_dispatch.jl`、`test/test_ffi_contract_dispatch.jl`、
`test/test_loading_dispatch.jl` です。`test/test_aqua.jl` でメソッドの曖昧性を
検査し、JET.jl で型推論を確認し、関連する FFI・ファイナライザ・ホットリロード
の統合テストも実行してください。生成バインディングの公開 API は
written-bindings のサーフェスフィクスチャでも検査されるため、内部の
生成処理を変えても公開バインディングを意図せず変更してはいけません。

## [変更箇所の案内](@id Where-to-look-when-changing-something)

| 変更 | ファイル | 検証 |
|------|----------|------|
| Rust ラッパー | core の codegen.rs | cargo test と golden corpus |
| マニフェスト | manifest.rs / extract.rs、Julia の manifest.jl | manifest / schema テスト |
| 型 | ffi_contract.jl | docs_generated |
| Julia ラッパー | julia_functions.jl / structs.jl | 機能別テスト |
| クレート生成 | crate_wrappers_expr.jl と crate_module_source.jl | crate_bindings / boundary_collect |
| キー | artifact_id.jl のみ | identity lint |
| ロード | loadpolicy.jl のみ | load lint / hot_reload_transaction |
| 呼び出し | codegen.jl / ruststr.jl | dispatch_cache / ベンチマーク |

調査用の例です。

```julia
RustCall.expand_inline(code).source           # the Rust that is actually compiled
RustCall.expand_inline(code).manifest         # what Julia is told about it
@macroexpand rust"""…"""                      # the Julia that is generated
RustCall.list_loaded_libraries()              # registered library names
RustCall.list_library_functions(lib)          # names a library registered
RustCall.inline_boundary_report(code)         # every boundary position and any refusal
RustCall.check_toolchain()                    # resolved rustc, cargo, extractor
```

deps を変えたら Julia テスト前に `julia --project deps/build.jl` で extractor を再ビルドします。[プロジェクトガイド](project_guide.md)も参照してください。

<!-- Translation source: ../../en/reference/native_tools.md. -->
# [ネイティブツール](@id Native-tools)

`Pkg.build("RustCall")` は2つの Rust クレートをビルドします。
`rustcall_helpers` ライブラリは `RustVec` などの Rust が所有する値を管理します。
`rustcall-extract` 実行ファイルは Rust のソースを読み、
[FFI マニフェスト](manifest.md)を出力します。

## [ビルド先と検索順序](@id Build-and-lookup-paths)

開発用のチェックアウトでは、Cargo は各成果物を `deps/<crate>/target/release/` に出力します。
インストール済みのパッケージでは、共有ディレクトリが読み取り専用でもビルドできるように、
バージョンごとの Scratch 領域を使います。検索時には `RUSTCALL_HELPERS` と
`RUSTCALL_EXTRACT` の指定が優先されます。パッケージを読み込む Julia プロセスで
次のように候補を確認できます。

```julia
RustCall.native_product_candidates(:rustcall_helpers)
RustCall.native_product_candidates(:extractor)
```

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "native_layout.jl")]
```

## [抽出器の識別](@id Extractor-identity)

ビルドスクリプトは抽出器と同じディレクトリに `rustcall-extract.identity.toml` を書きます。
標準のビルドでは、ここに記録したソースのダイジェストを使い、同等のビルド間で
[キャッシュ済みの成果物](artifacts.md)を共有します。Cargo の設定がビルドに影響する場合、
記録がない場合、または記録が実行ファイルと一致しない場合は、バイナリの内容から
抽出器を識別します。ソースを変更した後は `Pkg.build("RustCall")` で再ビルドすると
記録も更新されます。

```@autodocs
Modules = [RustCall]
Pages = [joinpath("src", "artifacts", "extractor_identity.jl")]
```

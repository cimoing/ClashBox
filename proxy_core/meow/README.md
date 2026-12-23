# meow-rs 鸿蒙内核

ClashBox 通过 `libmeow.so` 嵌入 [meow-rs](https://github.com/meow-rs/meow-rs) `v0.33.1`。源码以 submodule 放在 `proxy_core/meow/meow-rs`。

产物路径：`proxy_core/libs/arm64-v8a/libmeow.so`。

检出源码并重新编译：

```bash
git submodule update --init proxy_core/meow/meow-rs
OHOS_NATIVE_HOME=/path/to/native SDK proxy_core/meow/build-ohos.sh
```

脚本使用该 submodule 交叉编译静态库，再链接 NAPI 包装生成 `libmeow.so`。

## Windows

Windows 上无法执行 SDK 自带的 `aarch64-unknown-linux-ohos-clang` 包装脚本（它是 POSIX shell 脚本），请改用 `build-ohos.ps1`，它直接调用 `clang.exe` 并传入等价参数：

```powershell
powershell -ExecutionPolicy Bypass -File proxy_core\meow\build-ohos.ps1
```

- SDK 查找顺序：`-OhosNativeHome` → `OHOS_NATIVE_HOME` → `D:\AppData\Local\OpenHarmony\Sdk`、`%LOCALAPPDATA%\OpenHarmony\Sdk`、`DEVECO_SDK_HOME`（均支持 `<root>\native` 与 `<root>\<版本>\native`）→ PATH 中 DevEco Studio 自带的 SDK。
- 需要已安装 Rust stable；脚本会自动执行 `rustup target add aarch64-unknown-linux-ohos` 并检出 `meow-rs` 子模块。
- `-Target x86_64-unknown-linux-ohos` 可生成 x86_64 产物；`-OutDir` 可指定输出目录；`-Offline` 适合依赖已缓存的环境。
- SDK 路径含空格（如 `DevEco Studio`）时，脚本会在 `proxy_core\meow\ohos-sdk\` 下创建目录联接，该目录已被 `.gitignore` 忽略。
- 脚本结束后会用 `llvm-readelf` / `llvm-nm` 校验产物的架构、SONAME 与导出符号。

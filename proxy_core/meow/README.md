# meow-rs 鸿蒙内核

ClashBox 通过 `libmeow.so` 嵌入 [meow-rs](https://github.com/meow-rs/meow-rs) `v0.33.1`。

产物路径：`proxy_core/libs/arm64-v8a/libmeow.so`。

重新编译：

```bash
OHOS_NATIVE_HOME=/path/to/native SDK proxy_core/meow/build-ohos.sh
```

脚本会检出上游 `v0.33.1` 到 `vendor/meow-rs`，交叉编译静态库，再链接 NAPI 包装生成 `libmeow.so`。

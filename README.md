# ClashBox

#### 介绍

ClashBox是一个HarmonyOS NEXT(OpenHarmony)平台的代理软件，使用改版的ClashMate内核

注意：本仓库主要包含前端与 HAR；运行时内核以预置 `libflclash.so` 形式提供。改版后端完整源码暂不开源，说明见 `proxy_core/src/flclash/CORE_SOURCE.md`。

#### 食用方法

需要使用Auto-installer(https://github.com/likuai2010/auto-installer/)进行安装

#### 签名（开发者）

根目录 `build-profile.json5` 的 `signingConfigs` **不包含**证书口令；`products` 仍保留 `"signingConfig": "debug" | "release"` 名称关联。

请在 DevEco「Project Structure → Signing Configs」生成本地 material（名称需与上面一致），或参考 `build-profile.signing.example.json5`。未配置时 hvigor 可能仍报 `BUILD SUCCESSFUL`，但只会得到 `-unsigned` 包（日志常见 `No signingConfig found for product …`，且无 `SignHap`/`SignApp`）。若历史提交中曾出现签名口令，请轮换发布证书与 Profile。

#### 子模块

```bash
git submodule update --init --recursive
```

`xb_components`、`gvisor-ohos` 仍为子模块。未执行上述命令时，`xb_components` 为空目录，构建会失败。`flclash/core` 已移除错误挂载，勿再初始化旧的 Clash.Meta URL。

Windows 若 `gvisor-ohos` 源文件大量缺失，可先执行 `git config core.longpaths true` 后再 `git submodule update --init --force`。
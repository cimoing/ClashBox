# ClashBox

#### 介绍

ClashBox是一个HarmonyOS NEXT(OpenHarmony)平台的代理软件，使用改版的ClashMate内核

注意：本仓库主要包含前端与 HAR；运行时内核以预置 `libflclash.so` 形式提供。改版后端完整源码暂不开源，说明见 `proxy_core/src/flclash/CORE_SOURCE.md`。

#### 食用方法

需要使用Auto-installer(https://github.com/likuai2010/auto-installer/)进行安装

#### 签名（开发者）

根目录 `build-profile.json5` **不包含**证书口令。请在 DevEco「Project Structure → Signing Configs」配置，或参考 `build-profile.signing.example.json5`。若历史提交中曾出现签名口令，请轮换发布证书与 Profile。

#### 子模块

```bash
git submodule update --init --recursive
```

`xb_components`、`gvisor-ohos` 仍为子模块。`flclash/core` 已移除错误挂载，勿再初始化旧的 Clash.Meta URL。
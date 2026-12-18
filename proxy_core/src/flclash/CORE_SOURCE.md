# 内核源码说明（Critical 修复）

## 现状

- 应用运行依赖预置共享库：`proxy_core/libs/arm64-v8a/libflclash.so`（及工程打包路径下的同名产物）。
- 本仓库 **不再** 通过 git submodule 挂载错误的 `proxy_core/src/flclash/core`。
- 历史上 `.gitmodules` 中的 `https://github.com/xfz347/Clash.Meta.git` 实际检出内容为
  **崩坏星轨 Mihomo API 的 Python 客户端**，与 `go.mod` 中的
  `github.com/metacubex/mihomo`（Go 代理内核）无关，无法用于重编 `.so`。

## go.mod

- 已去掉 `replace github.com/metacubex/mihomo => ./core`。
- 默认从模块代理拉取已发布的 `github.com/metacubex/mihomo`（当前 `go.mod` 锁定版本）。
- `gvisor-ohos` 本地 replace 仍保留。

## 若要本地重编 `libflclash.so`

1. 准备鸿蒙 Go 工具链（`go-ohos`）与 OHOS Native SDK（见 `build.sh`）。
2. 将 **OHOS 适配过的** mihomo Go 源码放到 `proxy_core/src/flclash/core`（需含 `go.mod`，模块路径为 `github.com/metacubex/mihomo`）。
   - 上游 Go 树可参考 `MetaCubeX/mihomo` 的 `Alpha` / `Meta` 分支（注意：其 GitHub 默认分支曾被错误内容污染，勿用错误的 `main` 树）。
   - 本项目 README 声明改版后端暂不开源；公开树未必能直接编出与预置 `.so` 行为一致的产物。
3. 在 `go.mod` 中临时恢复：

   ```go
   replace github.com/metacubex/mihomo => ./core
   ```

4. 配置 `OHOS_NATIVE_HOME` 与 `go-ohos` 路径后执行 `build.sh`。

## 溯源建议

对已分发的 `libflclash.so` 建议在发版说明中记录：构建时间、工具链版本、对应 mihomo 提交（若可得）。仅依赖预置二进制时，审计范围应明确标注为「二进制黑盒」。

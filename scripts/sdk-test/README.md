# sdk-test —— 构建产物的运行时测试（smoke / r2r）

`release.yml` 与 `scheduled-build.yml` 在 build 之后，通过
`.github/workflows/sdk-test.yml`（`workflow_call`，内部把变体矩阵展开为
variant × suite(smoke,r2r) 的单 job 矩阵）按变体调用本目录脚本。
build 本身也统一在 `.github/workflows/build-sdk.yml`，矩阵由
`scripts/ci/gen-matrix.sh` 从 `config/targets.json` 生成；build artifact 采用
固定平铺布局（`bundle/` 目录上传：SDK tar、PSA tar、build-info、selfcheck）。

| 文件 | 作用 |
|---|---|
| `run-suite.sh` | 宿主侧入口：解包 SDK/PSA、准备 rootfs、透明模式 chroot 执行、汇总结果 |
| `guest-suite.sh` | guest 内执行：`smoke`（版本/`--info`/单文件发布+运行/abi-probe）或 `r2r`（4 个发布组合） |
| `hello/` | 极简测试项目模板（TFM 由被测 SDK 主版本替换） |
| `release-report.sh` | `release.yml` 的 report job 用：按 release_tag 汇总构建自检、发布后体检、smoke/r2r |

依赖的 nupkg 不访问外网：从本次构建 artifact 的 `Private.SourceBuilt.Artifacts.*.tar.gz`
里解出 `*.nupkg` 平铺到本地目录，作为 guest 内 `NuGet.Config` 的唯一 source；SDK 自带
`packs/` / `library-packs/` 提供运行时 pack 与 ILLink。旧分支的 `scripts/abi-probe`
（7 模式探针 + 浮点黄金值 + feed-check）已迁入仓库，smoke 阶段一并执行。

运行环境（依据 `~/research/qemu-loongarch/survey/REPORT.md` 与
`docs/abi-calibration.md`）：

- runner：`ubuntu-26.04`（QEMU 10.2.1，`qemu-user` + `qemu-user-binfmt` 安装后由
  systemd-binfmt 自动注册 loongarch64 透明执行）
- guest rootfs：GHCR 镜像 `ghcr.io/chenguohui/loongarch-test-rootfs:lns23-20261215` /
  `:alpine-20261215`（由研究阶段 prepared rootfs 导入）
- guest 环境变量：`DOTNET_ROOT` / `PATH`、`DOTNET_EnableWriteXorExecute=0`、
  `DOTNET_gcServer=0`、`DOTNET_gcConcurrent=0`、`DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1`
  —— 研究阶段 P1 的 10/10 通过组合
- ABI1.0（lns8）在 QEMU 下 SDK CLI 无法启动（老世界信号 ABI），
  `config/targets.json` 里 `runtime_test: unsupported`，不进入测试矩阵。

本地用法示例（需要 root 或免密 sudo，且已注册 binfmt、已有 rootfs 镜像/tar）：

```bash
bash scripts/sdk-test/run-suite.sh \
  --suite r2r \
  --artifact-dir artifacts \
  --rootfs-image ghcr.io/chenguohui/loongarch-test-rootfs:lns23-20261215 \
  --variant lns23 --abi abi2.0 --rid linux-loongarch64 --eflags 0x43 \
  --sdk-version 10.0.116 \
  --out-dir test-out
```

输出：`test-out/report.md`、`test-out/result.json`、`test-out/logs/`。

构建产物由 `build-sdk.yml` 的 `bundle/` 目录整体上传，artifact 内为平铺布局。

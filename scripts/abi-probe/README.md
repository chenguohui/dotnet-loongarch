# abi-probe —— ABI / 模拟器校准探针

在「目标镜像 × binfmt 模拟器 × SDK 的 ABI」这个矩阵里跑同一套程序，判定某个组合
**能不能真的跑 .NET**，而不是只看 `dotnet --info` 回不回版本号。

**结论、证据与 CI 形状的依据都在 [`docs/abi-calibration.md`](../../docs/abi-calibration.md)**，
这里只说怎么用。

| 文件 | 作用 |
|---|---|
| `Program.cs` / `probe.csproj` | 探针本体，7 个模式各起一个进程 |
| `golden.txt` | 浮点金标：跨模拟器/镜像/ABI 应逐位一致，不一致说明算错了 |
| `run-suite.sh` | 容器内：编译（或直接用 `PROBE_DLL`）+ 逐个模式跑，输出格式便于跨组合 diff |
| `run-on-image.sh` | 宿主侧驱动：把 SDK/探针挂进镜像跑上面那个 |
| `feed-check.sh` | x64 侧：验证 nupkg 源（本地 PSA 目录或龙芯 feed）里的 RID 包能被还原 |
| `binfmt.sh` | 宿主侧（本地容器/手动校准用）：注册/切换/恢复 loongarch64 的 binfmt handler |

现在的 CI 由 [`.github/workflows/sdk-test.yml`](../../.github/workflows/sdk-test.yml)（`workflow_call`，
被 `release.yml` 与 `scheduled-build.yml` 在 build 之后调用）和 [`scripts/sdk-test/`](../sdk-test/README.md)
驱动，运行在 ubuntu-26.04 runner 宿主 QEMU 10.2.1 的透明模式 chroot 里：
smoke job 在 x64 上编好 IL（`dotnet build scripts/abi-probe -p:ProbeTfm=net9.0`）后
在 guest 里 `dotnet exec`（`--dll`），并用 `feed-check.sh` 验证本地 PSA feed。
下面的 `binfmt.sh` / `run-on-image.sh` 仍可用于本地 Docker 手动校准。

```sh
./binfmt.sh fetch qemu-10.2.3-upstream tonistiigi/binfmt:latest
./binfmt.sh install qemu-10.2.3-upstream
./run-on-image.sh --sdk <SDK 目录> --image <测试镜像> [--deps '<装依赖命令>']
# 预编译跑法（CI 用的形状）：先 x64 上编，再挂进去 exec
dotnet build . -c Release -p:ProbeTfm=net9.0
./run-on-image.sh --sdk <SDK 目录> --image <测试镜像> \
    --dll bin/Release/net9.0/probe.dll --try-build
# …测完务必把宿主机恢复原样：
./binfmt.sh restore-ubuntu
```

`--sdk`、`--image`、`--deps`、`--invariant`、`--env`、`--dll`、`--try-build`
的说明见 `run-on-image.sh` 头部注释；各镜像要装什么依赖、为什么容器里必须
`ulimit -c 0`，见校准文档第七节。

> 探针目录是**只读**挂进容器的，编译在容器内的 `/tmp/probe-work` 里做，
> 不会在仓库工作树里留下 root 属主的 `bin/obj`。
> `--dll` 给的目录也是只读挂载（容器内 `/prebuilt`），exec 不写盘。

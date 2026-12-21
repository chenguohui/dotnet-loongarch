# ABI 校准实验

> 注（2026-12-21 迁入主分支时补）：本文写于 `test.yml` 时代；现在 CI 运行时测试由
> `release.yml` / `scheduled-build.yml` 在 build 之后通过 `.github/workflows/sdk-test.yml`
> 与 `scripts/sdk-test/` 执行，探针与校准脚本迁到 `scripts/abi-probe/`，结论与证据不变。
> QEMU/rootfs 选型依据另见 `~/research/qemu-loongarch/survey/REPORT.md`。

**目的**：在写 `test.yml` 之前，先搞清楚三件事 ——

1. 三个候选模拟器里，哪个能真正跑起 .NET；
2. 目标镜像（lns8 / lns23 / alpine）分别缺什么、需要什么环境变量；
3. ABI1.0 能不能在模拟下做**运行时**验证，还是只能静态检查。

结论直接决定 `test.yml` 的形状（哪些检查能做成门禁、哪些只能告警）。测量脚本见
`scripts/abi-probe/`，本文件记录的是**结论与证据**。

---

## 一、结论摘要

| 问题 | 结论 |
|---|---|
| 用哪个模拟器 | **上游 `tonistiigi/binfmt:latest`（qemu 10.2.3）**，`--install loong64`。两个 ABI 都用它 |
| 龙芯 fork（qemu 8.1.50） | **不可用**。`rt_sigaction` 一律被拒（EINVAL），任何用户态都跑不了 .NET |
| 本机发行版自带（qemu 8.2.2） | 只能跑新世界，跑 lns8 报 `libtinfo.so.6 ... Error 38`（ENOSYS） |
| ABI2.0（lns23 / alpine） | **全部通过**，含 build + 7 个探针模式，浮点值与真机黄金值逐位一致 |
| ABI1.0（lns8） | **SDK CLI 跑不起来**，根因见发现 1；但**运行时能跑**预编译应用，见发现 3 |
| ABI1.0 验收方式 | 降级为「静态检查 + `dotnet exec` 预编译探针」，`build` 与异常类模式预期失败 |
| 容器内编译（`dotnet build`） | **不能当门禁**：10.x/11.x 的 csc/MSBuild 在 qemu 下会崩，见发现 4。探针 IL 改在 x64 runner 上编好，容器里只 `dotnet exec` |

即：**`test.yml` 的 ABI2.0 部分可以做成硬门禁；ABI1.0 只能做有限验证，保持告警。**

---

## 二、方法论

### 判定 ABI 用 e_flags，不用解释器名

```console
$ LC_ALL=C readelf -h <elf> | grep Flags
# ABI1.0 → 0x3, DOUBLE-FLOAT, OBJ-v0
# ABI2.0 → 0x43, DOUBLE-FLOAT, OBJ-v1
```

`LC_ALL=C` 是硬前提（否则 `file`/`readelf` 的本地化输出会破坏文本匹配）。

解释器名**不能**用作判据：lns8 的 `bash`/`libc` 与 lns23 用的是同一个
`ld-linux-loongarch-lp64d.so.1`。但**我们自己构建的 SDK** 之间确实不同 —— ABI1.0 的
`dotnet` 请求 `/lib64/ld.so.1`，ABI2.0 的请求 `/lib64/ld-linux-loongarch-lp64d.so.1`，
这是 sysroot 的构建属性，正好也说明 lns8 里根本加载不了 ABI2.0 产物（反之亦然）。

### 在容器里测，不用 `qemu -L rootfs`

无 chroot 的 `qemu -L <rootfs>` 跑法有混杂因素（做过一轮，结果自相矛盾：lns23 报
`-c: echo OK: No such file or directory`、alpine 报 `Invalid ELF image for this architecture`），
已放弃。**唯一可信的载体是容器**：把模拟器注册进 binfmt_misc，然后
`docker run --platform linux/loong64 <测试镜像>`。

平台字符串必须是 `linux/loong64`（GOARCH 命名），`linux/loongarch64` 会被 docker 拒绝。

### 怎么证明「跑的确实是这个模拟器」

`binfmt.sh install <名字>` 把解释器指向 `/emu/<名字>`（= 本地文件），注册后
`/proc/sys/fs/binfmt_misc/qemu-loongarch64` 里的 `interpreter` 字段即证据；跑长命进程时
用 `ps` 复核。注意 `F` 标志：内核在**注册时**就打开解释器 fd 并缓存，**换了 emu 文件必须重新注册**。

### 探针

`scripts/abi-probe/Program.cs`，7 个模式各起一个进程：`hello / float / nre /
nre-unhandled / so / threads / io`。`float` 模式是确定性的，跨「模拟器 / 镜像 / ABI」
应当逐位一致 —— 用来抓静默的模拟错误。黄金值：

```
DOUBLE=21082011.08211887   FLOAT=501.0299   VEC=1389920
```

---

## 三、测量矩阵

`rc` 为探针退出码；`✓` = 全部模式符合预期，`△` = 部分通过，`✗` = 跑不起来。

| 模拟器 | lns8（ABI1.0） | lns23（ABI2.0） | alpine（musl） |
|---|---|---|---|
| 发行版 qemu 8.2.2 | ✗ `libtinfo.so.6 ... Error 38` | ✓ | 未测 |
| **上游 `binfmt:latest` qemu 10.2.3** | **△** shell ✓ / `--info` ✓ / CLI ✗ / 探针 △ | **✓** 全套 ~28s | **✓** 全套 ~76s |
| 龙芯 fork qemu 8.1.50 | ✗ `rt_sigaction` EINVAL | ✗ 同样 EINVAL | ✗（同因） |

三个模拟器里只有上游 10.2.3 能跑 .NET，且**新旧两个世界都能跑**。

（发行版 8.2.2 那一行的 lns23 只覆盖探针模式：2026-09-28 复测发现它连 `dotnet build`
都跑不完 —— `loongarch64-binfmt-P: QEMU internal SIGSEGV {code=MAPERR, addr=0x20}`，
见第十节发现 4。所以「8.2.2 能用」这个印象只对轻负载成立。）

---

## 四、发现 1：老世界内核 ABI —— `sigsetsize` 16 vs 8（ABI1.0 的关键）

lns8 里**每一个**信号相关的系统调用都被 qemu 拒绝，与模拟器版本无关：

```console
# 同一个 /bin/sh，同一台机器，只换镜像：
# lns8 (glibc 2.28)
1 rt_sigprocmask(SIG_BLOCK,NULL,0x00007c49e6d765e8,16) = -1 errno=22 (Invalid argument)
1 rt_sigaction(SIGCHLD,0x00007c49debff6f8,0x00007c49debff788) = -1 errno=22 (Invalid argument)
# lns23 (glibc 2.38)
1 rt_sigprocmask(SIG_BLOCK,NULL,0x000077e0cb5f3d18,8) = 0 (oldset=[])
1 rt_sigaction(SIGCHLD,0x000077e0cb4af6b8,0x000077e0cb4af748) = 0
# alpine (musl)
1 rt_sigprocmask(SIG_UNBLOCK,[33 34],NULL,8) = 0
```

第 4 个参数 `sigsetsize`：**lns8 传 16，lns23/alpine 传 8**。qemu 按主线内核的
`sizeof(sigset_t) == 8` 校验，因此老世界的每次调用都是 EINVAL。

这是**内核 ABI 层面的新旧世界差异**（老世界 `_NSIG=128` ⇒ 16 字节 sigset），
不是 e_flags 那种编译期标志。后果：

- 简单程序不受影响 —— glibc 多数调用点不检查返回值，`bash`/`ls` 照跑，
  但 `timeout` 会打印 `timeout: warning: sigprocmask: Invalid argument`；
- **依赖信号语义的程序会坏**：.NET 在 `PosixSignalRegistration` 上检查返回值并抛
  `IOException`，直接中断；运行时自己的 SIGSEGV 处理器也装不上（见发现 3）。

**从我们这边无法修复**：既改不了镜像里的老 glibc，也不能教 qemu 认识老 ABI。
所以 ABI1.0 的运行时验收只能在**真机**（老世界内核的 LoongArch 机器）上做。

---

## 五、发现 2：龙芯 fork 的 qemu 8.1.50 不可用

同一镜像（lns23）、同一命令，只换模拟器：

```console
# 龙芯 fork 8.1.50
1 rt_sigaction(SIGCHLD,0x0000555555d5b668,0x0000555555d5b6f8) = -1 errno=22 (Invalid argument)
# 上游 10.2.3
1 rt_sigaction(SIGCHLD,0x0000793488aaf658,0x0000793488aaf6e8) = 0
```

这次与 `sigsetsize` 无关（lns23 传的是 8），是 **fork 自己的 loongarch64 信号实现不完整**。
所以「ABI1.0 用龙芯 fork 模拟」这个初始方案不成立 —— fork 对 ABI1.0 也帮不上忙。

---

## 六、发现 3：ABI1.0 究竟能跑到哪一步

lns8 + ABI1.0 SDK（9.0.121，e_flags 0x3）+ 上游 10.2.3：

| 操作 | 结果 |
|---|---|
| `dotnet --info` | **✓** 正常打印 SDK 9.0.121 / Runtime 9.0.20（这条命令不触发首次运行配置） |
| `dotnet build` | **✗** 见下，两道墙 |
| `dotnet exec <预编译 dll>` | **✓ 部分通过**，见下 |

### `dotnet build` 的两道墙

第一道 —— 首次运行的 NuGet 迁移要建**命名互斥量**：

```
System.IO.IOException: Not enough storage is available to process this command. : 'NuGet-Migrations'.
One or more system calls failed: pthread_mutex_init(...) == ENOTSUP/EOPNOTSUPP;
   at System.Threading.Mutex.CreateMutexCore(...)  at NuGet.Common.Migrations.MigrationRunner.Run(...)
```

老 glibc 会探测 robust futex 支持，qemu 不支持 ⇒ 判定「无健壮互斥量」⇒ 返回 ENOTSUP。
glibc 2.38 已不做这个探测，所以 lns23 没事。

可以绕过：把首次运行哨兵**预先建好**（文件名从 `Microsoft.DotNet.Configurer.dll` 里
`strings -el` 得到）：

```sh
mkdir -p $DOTNET_CLI_HOME/.dotnet
touch $DOTNET_CLI_HOME/.dotnet/9.0.121.dotnetFirstUseSentinel \
      $DOTNET_CLI_HOME/.dotnet/9.0.121.aspNetCertificateSentinel
```

（注意 `DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1` **在 .NET 7+ 已是空操作**，别用那个。）

绕过之后是第二道墙 —— MSBuild 转发前要注册 Ctrl+C 处理器：

```
Unhandled exception: System.IO.IOException: Invalid argument
   at System.Runtime.InteropServices.PosixSignalRegistration.Register(PosixSignal signal, Action`1 handler)
   at System.Console.add_CancelKeyPress(...)
   at Microsoft.DotNet.Tools.MSBuild.MSBuildForwardingApp.Execute()
```

这就是发现 1 的 `sigaction` EINVAL，**没有绕过办法**（该注册是无条件的）。

### `dotnet exec` 预编译 dll：能跑，但异常类路径会真崩

IL 是平台中立的，所以用 ABI2.0 的 SDK 编出 `probe.dll`，交给 ABI1.0 的运行时执行
（`dotnet exec` 不走 MSBuild 转发，因此不碰第二道墙；第一道墙用哨兵绕过）：

| 模式 | ABI1.0 结果 | 预期 |
|---|---|---|
| `hello` | ✓ rc=0，rid=linux-loongarch64，Runtime 9.0.20 | rc=0 |
| `float` | ✓ rc=0，**黄金值与 lns23/alpine 完全一致** | rc=0 |
| `threads` | ✓ rc=0，THREADS=160000，GC_OK=True | rc=0 |
| `io` | ✓ rc=0 | rc=0 |
| `nre` | ✗ **rc=139（SIGSEGV）** | rc=0（应被捕获） |
| `nre-unhandled` | ✗ rc=139 | rc=134（运行时自己 abort 并打印栈） |
| `so` | ✗ rc=139 | rc=134 |

解释得很干净：**运行时装不上 SIGSEGV 处理器**，所以凡是「靠硬件异常 + 信号处理器」
实现的路径（空引用、栈溢出保护页）都变成真正的段错误，运行时来不及介入，
因而也**没有**它自己的诊断输出。

也就是说：ABI1.0 的 JIT、GC、futex、文件 IO、浮点/向量模拟**都是对的**
（浮点逐位一致是强证据），坏的只是信号相关的那一层。

---

## 七、目标镜像的环境依赖（`test.yml` 必须处理）

| 镜像 | 缺什么 | 处理 |
|---|---|---|
| lns8 | 无 ICU；有 libstdc++/libgcc_s/libz；`/lib64/ld.so.1` ✓ | `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1` |
| lns23 | 无 ICU；有 libstdc++/libgcc_s/libz/tzdata | 同上 |
| alpine | **无 libstdc++/libgcc_s**（.NET muxer 必需） | `apk add --no-cache libstdc++`；想用 ICU 再加 `icu-libs` |

其他踩过的坑：

- **容器里必须 `ulimit -c 0`**。缺 ICU 时 .NET 会在 `CultureInfo` 静态构造里 SIGABRT，
  qemu 随即写 guest core dump —— 现象是**零 CPU 的「假死」**（实测挂了 11 分钟），
  很难查。alpine 装 `icu-libs` 后 `INVARIANT=0` 也能正常跑。
- **binfmt 解释器路径在注册进程的命名空间里解析**。用特权容器注册时，若解释器是
  宿主路径（如 `/usr/libexec/qemu-binfmt/loongarch64-binfmt-P`），必须把该路径挂进容器；
  而且那个文件是**相对符号链接**（`-> ../../bin/qemu-loongarch64-static`），链接目标
  `/usr/bin/qemu-loongarch64-static` 也要一起挂，否则报的是一句误导性的 ENOENT。
- 上游镜像装架构参数是 `--install loong64`，龙芯 fork 是 `--install loongarch64`；
  已存在条目时安装会**静默跳过**，切换必须先 `--uninstall`。
- 一个架构在 binfmt_misc 里只能有一个 handler（只匹配 ELF 头的 e_machine，**不看 e_flags**），
  所以 ABI1.0/ABI2.0 不可能同时注册 —— 这是 `test.yml` 必须**每个 ABI 一个 job** 的根本原因。

---

## 八、对 `test.yml` 的建议（已实现）

实现见 [`.github/workflows/test.yml`](../.github/workflows/test.yml)：每个
(Release × 变体) 一个 job，先做 nupkg feed 校验，再在目标镜像里跑探针。
下面 1–5 条是本节原本的结论，6–7 是实现时补上、本节原先没写的：

1. **两个 ABI 都用 `tonistiigi/binfmt:latest`**，`--install loong64`。
   （原方案给 ABI1.0 用龙芯 fork，已证伪，见发现 2。）
2. 每个 ABI 一个 job，各自注册/卸载自己的 handler。
3. ABI2.0（lns23 + alpine）：`dotnet build` + 全 7 模式探针，**做成硬门禁**。
4. ABI1.0（lns8）：`dotnet --info` + `dotnet exec` 预编译探针的
   `hello/float/threads/io` 四个模式，**保持告警**（job 级 `continue-on-error`）；
   `build` 与 `nre/nre-unhandled/so` 标注为已知失败（原因写进 job summary），
   不要当回归信号。
5. 探针的 IL 产物可以只编一次（平台中立），两个 ABI 复用同一份 `probe.dll`。
6. **x64 侧校验 nupkg feed**（`scripts/abi-probe/feed-check.sh`）：把被测 SDK
   `packs/` 下的 RID 包（id 与版本都从 SDK 读，不写死）声明成 `PackageDownload`，
   只留该 ABI 的 feed 一个源还原一遍。**不能在容器里用被测 SDK 自包含发布来验** ——
   SDK 自带这些 pack，那样永远走不到 feed，是假通过。这些包 nuget.org 上没有
   （已逐个核对 404），所以还原成功即证明包是龙芯 feed 供的。
   > CI 上实测（2026-09-28）：两个 feed 的服务索引都把 `PackageBaseAddress` 公布成
   > **http://**（nginx 再 301 到 https），而 NuGet 9.0.2xx 起默认拒绝 HTTP 资源端点
   > （`NU1302`）。消费者要还原就必须给该源加 `allowInsecureConnections="true"`，
   > 所以 `feed-check.sh` 里也是这么配的。**推送不受影响**（走 PackagePublish）。
   > 理想解是让龙芯把索引里的地址改成 https。
7. **测试矩阵从已发布的资产反推**，不照 `config/targets.json` 的期望填：变体构建
   失败时 Release 里就没有它的 SDK（实测 `v9.0.121-abi2.0` 只剩 glibc 一份），
   按期望填会得到一堆「资产不存在」的假失败。映射方式：tag 后缀给 ABI、资产名给
   RID，(ABI, RID) 唯一确定变体。
8. **探针 IL 一律在 runner 上编**（TFM = 被测运行时主版本 ∩ runner SDK 上限），
   容器里只 `dotnet exec`；容器内编译保留为信息性步骤（`--try-build`）——
   依据见第十节发现 4。第 5 条说的「两个 ABI 复用同一份 IL」由此扩展到全部变体。
9. 解包后先做一次 **ELF 解释器 vs RID** 的一致性检查，把「资产与 RID 不符」
   直接报出来，而不是让它伪装成模拟器/依赖问题 —— 依据见第十节发现 5。

`config/targets.json` 里相应新增了 `binfmt_arch` / `runtime_test`（ABI 级）与
`test_image` / `test_deps` / `test_invariant`（变体级）来承载这些差异。

---

## 九、复现步骤

```sh
cd scripts/abi-probe

# 1) 取模拟器（从 binfmt 镜像里抠出 qemu 二进制）
./binfmt.sh fetch qemu-10.2.3-upstream tonistiigi/binfmt:latest

# 2) 注册（会顶掉现有 loongarch64 handler）
./binfmt.sh install qemu-10.2.3-upstream
./binfmt.sh status

# 3) 跑探针（--deps 里放镜像特有的准备动作）
./run-on-image.sh --sdk /path/to/sdk-abi2.0 \
    --image lcr.loongnix.cn/loongnix-server/loongnix-server:23.3

./run-on-image.sh --sdk /path/to/sdk-musl \
    --image lcr.loongnix.cn/library/alpine:3.24.1 \
    --deps 'apk add --no-cache libstdc++ icu-libs' --invariant 0

# 4) ABI1.0：先建哨兵，再跑预编译探针
./run-on-image.sh --sdk /path/to/sdk-abi1.0 \
    --image cr.loongnix.cn/loongson/loongnix-server:8.4 \
    --deps 'mkdir -p /tmp/dotnet-home/.dotnet; touch /tmp/dotnet-home/.dotnet/9.0.121.dotnetFirstUseSentinel'

# 5) 收工务必恢复宿主机原来的 handler
./binfmt.sh restore-ubuntu
```

## 十、CI 实测（2026-09-28）：发现 4 与发现 5

`test.yml` 第一次真跑（7 个 job）暴露的两件事：前者改变了 workflow 的形状，
后者抓到一个**发布缺陷**。

### 发现 4：容器内编译在 qemu 下对 10.x/11.x 不可靠

| 被测 SDK | 镜像 | 容器内 `dotnet build` 的结果 |
|---|---|---|
| 9.0.121（ABI1.0） | lns8 | ✗ 预期内：发现 1 的信号 ABI 墙（`PosixSignalRegistration` IOException） |
| 9.0.121（ABI2.0） | lns23 | **✓ ~22s** |
| 10.0.112（ABI2.0） | lns23 | ✗ csc 崩：`UnhandledException at DynamicClass.Regex3_Scan` → `qemu: uncaught target signal 6 (Aborted)` |
| 11.0.100-rc.1（ABI2.0） | alpine | ✗ MSBuild 崩：`MSB4018` NRE at `InvokeStub_CheckForImplicitPackageReferenceOverrides.set_PackageReferenceItems`，连带 `MSB4026` / `MSB4063` |

同批 job 里**只有编译这一步崩**：9.0 在 lns23 上能编，10.x/11.x 编不动；而再往下
`dotnet exec` 预编译 IL 时，v10.0.112-abi1.0 那个 job 是**通过**的。所以坏的是工具链
（csc / MSBuild 这类重托管负载）在 qemu 下的稳定性，不是被测运行时本身。

**处理**（`test.yml` 现在的形状）：探针 IL 一律在 x64 runner 上编好（IL 平台中立，
预编译再执行不损失覆盖面），容器里只 `dotnet exec`；容器内编译降级为信息性步骤
（`run-on-image.sh --try-build`，成败只记录、不判定），用来观察这个问题有没有好转。
附带一条约束：IL 的 TFM 只能取**被测运行时主版本**与 **runner SDK 上限**的较小者 ——
`RollForward=LatestMajor` 只向前滚，net10 的 IL 放到 9.0 运行时上直接 rc=150
（CI 第一轮就是这么挂的），而 runner 上也没有 net11 的 targeting pack。

### 发现 5：资产名与实际 RID 不符（musl 构建被标成 glibc）

`v9.0.121-abi2.0` 里的 `dotnet-sdk-9.0.121-linux-loongarch64.tar.gz` **实际是 musl 构建**：

- 宿主机上 `dotnet --info` 报 `qemu-loongarch64: Could not open '/lib/ld-musl-loongarch64.so.1'`
  —— 它请求的是 musl 加载器；
- 体积 521M（同版本真 glibc 包是 712M）；
- `LC_ALL=C readelf -l dotnet` 的 `[Requesting program interpreter: …]` 一望即知。

在 glibc 镜像里跑它，报错会伪装成「模拟器打不开某个 .so」这类环境问题，很容易查错方向。
**处理**（按已定决策：先只改诊断，不重做这次发布）：`test.yml` 在解包后立刻比对
「ELF 解释器 vs RID」，不符就 `::error::` 报「这个资产其实是 musl 构建，资产名不可信」。
真正的修复在构建侧 —— `scripts/selfcheck.sh` 目前只查 e_flags、不查解释器（待补）。

### 本地复核（同一份预编译 IL，qemu 10.2.3）

| SDK | 镜像 | 结果 |
|---|---|---|
| 9.0.118 | lns23 | `build=try` → **rc=0**；7 模式全过，`RESULT=pass` |
| 9.0.121（ABI1.0） | lns8 | `build=try` → rc=1（预期的那道墙）；`hello/float/threads/io` 全过，`RESULT=pass` |

即新形状（runner 编 IL + 容器内 `dotnet exec`、容器内编译仅信息）在两类镜像上都成立。
顺带一条：同一份源码在两处编出的 `probe.dll` md5 相同（`71aa6afc…`），说明这份 IL
是确定性的，跨 runner 复现不成问题。

---

## 附：关键测量数值

- lns23 + 上游 10.2.3：全套 27.3s（build ~22s），`so` 模式重复 261968 次
- alpine + 上游 10.2.3：全套 76.4s（含 apk 装包），`so` 重复 261979 次
  （重复次数取决于栈大小，跨镜像**本来就会不同**，不是判据；只有 `float` 三个值要求逐位一致）
- lns8 + 上游 10.2.3：`nre`/`so` 为 rc=139（SIGSEGV），其余见发现 3

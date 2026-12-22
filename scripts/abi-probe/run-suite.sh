#!/bin/sh
# ============================================================================
# run-suite.sh —— 在「被测镜像内部」编译并逐个模式跑探针（由 run-on-image.sh 挂进去）
#
# 用法（容器内）：SDK_DIR=/sdk PROBE_DIR=/probe sh /probe/run-suite.sh
#
# 环境变量：
#   SDK_DIR       被测 SDK 的根目录（默认 /sdk）
#   PROBE_DIR     探针源码目录（默认 /probe，只读挂载）
#   PROBE_MODES   要跑哪些模式（默认全部 7 个）。ABI1.0 只能跑 hello float threads io，
#                 因为老世界内核 ABI 下装不上 SIGSEGV 处理器，异常类模式会真崩溃 —— 见
#                 docs/abi-calibration.md 发现 1/3。跳过而不是「预期失败」，
#                 免得把已知问题混进失败信号里。
#   PROBE_DLL     已有 IL 产物（不编译，直接 dotnet exec）—— ABI1.0 的 SDK 编不动，
#                 只能拿别处编好的 dll 来跑运行时。
#   TRY_BUILD     配合 PROBE_DLL：仍然在容器里编一次，但**只作信息、不参与判定**。
#                 默认 0。10.x/11.x 的 csc/MSBuild 在 qemu 下会随机崩（实测见
#                 docs/abi-calibration.md 发现 4），门禁不能建在会崩的工具链上；
#                 开着它是为了持续观察这个问题有没有好转。
#   EXPECT_RID    期望的 RID（如 linux-musl-loongarch64），给了就断言
#   BUILD_TIMEOUT 容器内编译的超时秒数（默认 300）—— 真实编译只要几十秒，
#                 留 5 分钟是给信息性编译兜底用的，别让它在 10.x/11.x 上白占 job 时间
#   MODE_TIMEOUT  每个探针模式的超时秒数（默认 300）—— qemu 下有「零 CPU 假死」的先例
#
# 输出格式固定（### 锚点 + 每模式 rc + ### RESULT），便于跨组合 diff 和机器解析。
# 任何一项不达预期都以非 0 退出。
# ============================================================================
set -u

SDK_DIR=${SDK_DIR:-/sdk}
PROBE_DIR=${PROBE_DIR:-/probe}
WORK_DIR=${WORK_DIR:-/tmp/probe-work}
PROBE_MODES=${PROBE_MODES:-hello float nre nre-unhandled so threads io}
EXPECT_RID=${EXPECT_RID:-}
PROBE_DLL=${PROBE_DLL:-}    # set -u 下必须给默认值：不预编译时它压根不会被设
TRY_BUILD=${TRY_BUILD:-0}
BUILD_TIMEOUT=${BUILD_TIMEOUT:-300}
MODE_TIMEOUT=${MODE_TIMEOUT:-300}
BUILD_LOG=/tmp/probe-build.log

status=0
note() { printf '%s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; status=1; }

[ -x "$SDK_DIR/dotnet" ] || { echo "### ERROR: $SDK_DIR/dotnet 不可执行"; exit 90; }

# 被测 SDK 自带的运行时版本 = 期望运行时版本，由产物目录推导（不写死，免得跟着版本改）
RUNTIME_VER=$(basename "$(ls -d "$SDK_DIR"/shared/Microsoft.NETCore.App/*/ 2>/dev/null | sort -V | tail -1)" 2>/dev/null)
[ -n "$RUNTIME_VER" ] || { echo "### ERROR: $SDK_DIR 下找不到 shared/Microsoft.NETCore.App/*"; exit 90; }
note "### sdk_runtime=$RUNTIME_VER"
# 容器内编译用的 TFM：取被测运行时的主版本，各主版本的 SDK 只带自己那个 targeting pack。
# （runner 上预编译那份 IL 的 TFM 由 test.yml 另算，那份还要受 runner SDK 上限约束。）
TFM="net${RUNTIME_VER%%.*}.0"

# 用被测 SDK 在容器里编一次探针。只回编译的 rc，成败由调用方判定。
# 必须套 timeout：qemu 下 .NET 有「零 CPU 假死」的先例（缺 ICU 时在 CultureInfo
# 静态构造里 SIGABRT、qemu 去写 guest core，实测挂过 11 分钟），没有超时会把整个
# CI job 拖到 90 分钟上限、还看不出卡在哪。
build_probe() {
  # 探针目录是只读挂进来的（免得在仓库工作树里留下 root 属主的 bin/obj），
  # 复制一份到容器内的可写目录再编译。
  mkdir -p "$WORK_DIR" || { echo "### ERROR: 建不出 $WORK_DIR"; return 90; }
  cp "$PROBE_DIR"/*.cs "$PROBE_DIR"/*.csproj "$WORK_DIR"/ || { echo "### ERROR: 复制探针源码失败"; return 90; }
  cd "$WORK_DIR" || return 90

  # 注意：这里不能写成 `dotnet build ... | tail`，那样 $? 拿到的是 tail 的退出码，
  # 构建真失败了也会被当成成功。所以重定向到文件，再单独取 rc。
  timeout "$BUILD_TIMEOUT" "$SDK_DIR/dotnet" build -c Release --nologo -v q -p:ProbeTfm="$TFM" > "$BUILD_LOG" 2>&1
  return $?
}

if [ -n "$PROBE_DLL" ]; then
  [ -f "$PROBE_DLL" ] || { echo "### ERROR: PROBE_DLL=$PROBE_DLL 不存在"; exit 90; }
  # 预编译产物的配套文件必须同目录（runtimeconfig 决定回滚策略，deps 决定依赖图）
  for ext in runtimeconfig.json deps.json; do
    [ -f "${PROBE_DLL%.dll}.$ext" ] || { echo "### ERROR: ${PROBE_DLL%.dll}.$ext 缺失"; exit 90; }
  done
  RUN_DLL=$PROBE_DLL
  if [ "$TRY_BUILD" = 1 ]; then
    # 信息性编译：门禁跑的是上面那份预编译 IL，这里的成败只记录、不判定
    note "### build=try（信息性；判定用 $PROBE_DLL）"
    note "### tfm=$TFM"
    build_probe
    brc=$?
    echo "### try_build_rc=$brc"
    if [ "$brc" -eq 0 ]; then
      note "### 容器内编译成功（本变体没踩到 qemu 工具链问题）"
    else
      # 只给尾部：这一步的失败当前是**预期**的（10.x/11.x），日志全文在容器里的
      # $BUILD_LOG，容器一退就没了，所以留尾部足够看出崩在哪
      [ "$brc" -eq 124 ] && echo "### 注意：容器内编译超时（${BUILD_TIMEOUT}s）被杀"
      echo "--- build 输出后 12 行（全文见容器内 $BUILD_LOG，已随容器销毁）---"
      tail -12 "$BUILD_LOG"
    fi
  else
    note "### build=skipped (prebuilt $PROBE_DLL)"
  fi
else
  note "### build"
  note "### tfm=$TFM"
  build_probe
  brc=$?
  echo "### build_rc=$brc"
  if [ "$brc" -ne 0 ]; then
    [ "$brc" -eq 124 ] && echo "### 注意：编译超时（${BUILD_TIMEOUT}s）被杀"
    echo "--- build 输出前 25 行 ---"; head -25 "$BUILD_LOG"
    echo "--- build 输出后 10 行 ---"; tail -10 "$BUILD_LOG"
    echo "### RESULT=fail"
    exit "$brc"
  fi
  RUN_DLL="$WORK_DIR/bin/Release/$TFM/probe.dll"
fi

for m in $PROBE_MODES; do
  echo "### $m"
  timeout "$MODE_TIMEOUT" "$SDK_DIR/dotnet" exec "$RUN_DLL" "$m" > "/tmp/probe-$m.log" 2>&1
  rc=$?
  # 展示时滤掉 `timeout: warning: sigprocmask: Invalid argument`：lns8 的每个进程都会
  # 打一条（老世界信号 ABI 的表现，见 docs/abi-calibration.md 第四、五节），是预期噪音。
  # 只滤展示，不动日志文件 —— 黄金值/运行时断言读的仍是原始日志。
  grep -v '^timeout: warning: sigprocmask' "/tmp/probe-$m.log" | head -10
  echo "### $m rc=$rc"
  case "$m" in float) float_rc=$rc ;; esac
  # 超时不是「模式失败」而是「模拟器卡住」——分开报，免得当成回归信号
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    fail "$m 超时（${MODE_TIMEOUT}s）被强杀 —— qemu 下的零 CPU 假死？见 docs/abi-calibration.md 第七节"
    continue
  fi
  case "$m" in
    hello)   [ "$rc" -eq 0 ] || fail "hello rc=$rc" ;;
    float)   [ "$rc" -eq 0 ] || fail "float rc=$rc" ;;
    threads) [ "$rc" -eq 0 ] || fail "threads rc=$rc" ;;
    io)      [ "$rc" -eq 0 ] || fail "io rc=$rc" ;;
    nre)                [ "$rc" -eq 0 ]   || fail "nre 应被捕获（rc=0），实际 rc=$rc" ;;
    nre-unhandled|so)   [ "$rc" -eq 134 ] || fail "$m 应 rc=134（运行时自己 abort），实际 rc=$rc" ;;
  esac
done

# 浮点黄金值：跨「模拟器 / 镜像 / ABI」应当逐位一致，不一致说明模拟或运行时算错了。
# float 自己没跑成（超时/崩溃）时压根没有可比输出，跳过 —— 否则会刷一屏误导性的
# 「黄金值不符 (缺)」，把真正的信号（超时/崩溃）淹掉。
if printf '%s ' $PROBE_MODES | grep -q 'float '; then
  if [ "${float_rc:-99}" -eq 0 ]; then
    note "### golden"
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      if grep -qxF "$line" /tmp/probe-float.log; then
        note "  OK   $line"
      else
        fail "黄金值不符: 期望 $line，实际 $(grep -E "^${line%%=*}=" /tmp/probe-float.log || echo '(缺)')"
      fi
    done < "$PROBE_DIR/golden.txt"
  else
    note "### golden=skipped（float 模式 rc=${float_rc:-未跑到}）"
  fi
fi

# 跑的是不是这个 SDK 自带的运行时？（防止误用镜像里的其它 dotnet）
if printf '%s ' $PROBE_MODES | grep -q 'hello '; then
  note "### runtime_check"
  # Environment.Version 不带 prerelease 后缀（12.0.0-alpha.1.x 只打印 version=12.0.0），
  # 而 FrameworkDescription 带完整版本（framework=.NET 12.0.0-alpha.1.x）；两者任一匹配即可
  if grep -qF "version=$RUNTIME_VER" /tmp/probe-hello.log \
     || grep -qF "framework=.NET $RUNTIME_VER" /tmp/probe-hello.log; then
    note "  OK   运行时版本 $RUNTIME_VER"
  else
    fail "运行时版本不是 $RUNTIME_VER: $(grep -oE 'framework=[^ ]*|version=[^ ]*' /tmp/probe-hello.log | tr '\n' ' ' || echo '(缺)')"
  fi
  if [ -n "$EXPECT_RID" ]; then
    grep -q "rid=$EXPECT_RID" /tmp/probe-hello.log \
      && note "  OK   RID $EXPECT_RID" \
      || fail "RID 不是 $EXPECT_RID: $(grep -o 'rid=[^ ]*' /tmp/probe-hello.log || echo '(缺)')"
  fi
fi

if [ "$status" -eq 0 ]; then echo "### RESULT=pass"; else echo "### RESULT=fail"; fi
exit "$status"

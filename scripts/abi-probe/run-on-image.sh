#!/usr/bin/env bash
# ============================================================================
# run-on-image.sh —— 宿主侧驱动：把 SDK 与探针挂进被测镜像，在里面跑 run-suite.sh
#
# 用法：
#   run-on-image.sh --sdk <SDK 目录> --image <镜像> [--deps '<装依赖命令>']
#                   [--invariant 0|1] [--env VAR=VAL]... [--dll <预编译 probe.dll>]
#                   [--try-build] [-- '<容器内命令>']
#
#   --deps       在跑探针前先执行的装依赖命令，例如 alpine 上的
#                'apk add --no-cache libstdc++ icu-libs'。
#                alpine 基础镜像没有 libstdc++/libgcc_s，而 .NET 的 muxer 需要它们，
#                不加这步会直接 `Error loading shared library libstdc++.so.6`。
#   --invariant  默认 1：设 DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 绕过 ICU。
#                目标镜像里没有 ICU（如 lns8/lns23 的默认安装）时必须为 1，
#                否则 .NET 会在 CultureInfo 静态构造里 SIGABRT —— 表现为「卡住」，
#                实际是 qemu 在写 guest core，非常费解。
#   --env        额外传环境变量，可重复。传给 run-suite.sh 的开关也走这里，例如
#                --env 'PROBE_MODES=hello float threads io'（ABI1.0）
#                --env EXPECT_RID=linux-musl-loongarch64
#   --dll        预编译的 IL 产物（连同 .runtimeconfig.json / .deps.json 放在同一目录）。
#                给了就不在被测镜像里编译，直接 dotnet exec —— ABI1.0 的 SDK 编不动，
#                只能这么跑运行时。挂到容器内 /prebuilt/ 下。
#   --try-build  配合 --dll：仍然在容器里编一次，但**只作信息**（成败不影响退出码）。
#                用途是持续观察「容器内编译在 qemu 下到底稳不稳」——10.x/11.x 上会崩，
#                见 docs/abi-calibration.md 发现 4；门禁跑的是那份预编译 IL。
#
# 前置条件：宿主的 loongarch64 binfmt handler 已注册（binfmt.sh install <emu>），
# 且目标镜像有 linux/loong64 平台（注意不是 linux/loongarch64，docker 不认那个）。
# ============================================================================
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SDK_DIR='' IMAGE='' DEPS='' INVARIANT=1 DLL='' TRY_BUILD=0
ENVS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --sdk)       SDK_DIR=${2:?}; shift 2 ;;
    --image)     IMAGE=${2:?}; shift 2 ;;
    --deps)      DEPS=${2:?}; shift 2 ;;
    --invariant) INVARIANT=${2:?}; shift 2 ;;
    --env)       ENVS+=(-e "${2:?}"); shift 2 ;;
    --dll)       DLL=${2:?}; shift 2 ;;
    --try-build) TRY_BUILD=1; shift ;;
    -h|--help)   sed -n '2,34p' "$0"; exit 0 ;;
    --)          shift; break ;;
    *)           break ;;
  esac
done

[ -n "$SDK_DIR" ] && [ -n "$IMAGE" ] || { echo "必须给 --sdk 与 --image（-h 看用法）" >&2; exit 2; }
[ -x "$SDK_DIR/dotnet" ] || { echo "$SDK_DIR/dotnet 不存在或不可执行" >&2; exit 2; }

DLL_ARGS=()
if [ -n "$DLL" ]; then
  [ -f "$DLL" ] || { echo "$DLL 不存在" >&2; exit 2; }
  DLL_DIR=$(cd "$(dirname "$DLL")" && pwd)
  DLL_ARGS=(-v "$DLL_DIR":/prebuilt:ro -e "PROBE_DLL=/prebuilt/${DLL##*/}")
fi
# --try-build 只在 --dll 下有意义：没有 --dll 时，编译本来就是门禁本身
if [ "$TRY_BUILD" = 1 ]; then
  if [ -n "$DLL" ]; then ENVS+=(-e TRY_BUILD=1)
  else echo "注意：--try-build 要和 --dll 一起用才有效果，本次忽略" >&2; fi
fi

CMD=${1:-sh /probe/run-suite.sh}
if [ -n "$DEPS" ]; then
  # 装依赖失败就别往下走了，否则后面全是看不懂的连锁错误
  CMD="$DEPS > /tmp/probe-deps.log 2>&1 || { echo '### deps_rc='\$?; tail -20 /tmp/probe-deps.log; exit 80; }; $CMD"
fi

exec docker run --rm --platform linux/loong64 \
  -v "$SDK_DIR":/sdk \
  -v "$HERE":/probe:ro \
  "${DLL_ARGS[@]}" \
  -e DOTNET_CLI_TELEMETRY_OPTOUT=1 -e DOTNET_NOLOGO=1 \
  -e DOTNET_CLI_HOME=/tmp/dotnet-home -e HOME=/tmp \
  -e DOTNET_SYSTEM_GLOBALIZATION_INVARIANT="$INVARIANT" \
  "${ENVS[@]}" \
  "$IMAGE" /bin/sh -c "ulimit -c 0; $CMD"

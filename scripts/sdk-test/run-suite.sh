#!/usr/bin/env bash
# ============================================================================
# run-suite.sh —— SDK 运行时测试宿主侧入口（smoke / r2r）
#
# 运行环境要求：
#   * x86_64 Linux VM/容器（GitHub runner ubuntu-26.04），已装 qemu-user 与
#     qemu-user-binfmt，且 /proc/sys/fs/binfmt_misc/qemu-loongarch64 已注册
#     （Ubuntu 26.04 上 apt 安装后 systemd-binfmt 自动注册；显式模式不可用，
#     见 docs/abi-calibration.md）
#   * 能以 root 执行 mount/chroot（脚本自动用 sudo，或以 root 运行）
#
# 流程：
#   1. 解包 SDK tar 与 PSA tar（只取 *.nupkg，作为本地 NuGet feed）
#   2. 准备 guest rootfs（--rootfs-image 从 GHCR 导出，或 --rootfs-tar 直接解包）
#   3. 绑定挂载 /sdk、/nuget、/work 后 chroot 进入，透明模式执行 guest-suite.sh
#   4. 收集 checks.tsv / r2r-stages.tsv / meta.txt，生成 result.json 与 report.md
#
# 用法：
#   scripts/sdk-test/run-suite.sh \
#     --suite smoke|r2r \
#     (--artifact-dir DIR | --sdk-tar FILE --psa-tar FILE) \
#     (--rootfs-image REF | --rootfs-tar FILE) \
#     --variant lns23 --abi abi2.0 --rid linux-loongarch64 --eflags 0x43 \
#     [--sdk-version 10.0.116] [--invariant 1|0] \
#     [--probe-dll-dir DIR] [--feed-check] \
#     --out-dir DIR [--work-dir DIR] [--keep-work]
# ============================================================================
set -uo pipefail

SUITE=""
ARTIFACT_DIR=""
SDK_TAR=""
PSA_TAR=""
ROOTFS_IMAGE=""
ROOTFS_TAR=""
VARIANT=""
ABI=""
RID=""
EFLAGS=""
SDK_VERSION=""
INVARIANT="1"
PROBE_DLL_DIR=""
RUN_FEED_CHECK=0
OUT_DIR=""
WORK_DIR=""
KEEP_WORK=0
SUITE_TIMEOUT=""

while [ $# -gt 0 ]; do
  case "$1" in
    --suite)        SUITE=${2:-};        shift 2 ;;
    --artifact-dir) ARTIFACT_DIR=${2:-}; shift 2 ;;
    --sdk-tar)      SDK_TAR=${2:-};      shift 2 ;;
    --psa-tar)      PSA_TAR=${2:-};      shift 2 ;;
    --rootfs-image) ROOTFS_IMAGE=${2:-}; shift 2 ;;
    --rootfs-tar)   ROOTFS_TAR=${2:-};   shift 2 ;;
    --variant)      VARIANT=${2:-};      shift 2 ;;
    --abi)          ABI=${2:-};          shift 2 ;;
    --rid)          RID=${2:-};          shift 2 ;;
    --eflags)       EFLAGS=${2:-};       shift 2 ;;
    --sdk-version)  SDK_VERSION=${2:-};  shift 2 ;;
    --invariant)    INVARIANT=${2:-};    shift 2 ;;
    --probe-dll-dir) PROBE_DLL_DIR=${2:-}; shift 2 ;;
    --feed-check)   RUN_FEED_CHECK=1;    shift ;;
    --out-dir)      OUT_DIR=${2:-};      shift 2 ;;
    --work-dir)     WORK_DIR=${2:-};     shift 2 ;;
    --keep-work)    KEEP_WORK=1;         shift ;;
    --suite-timeout) SUITE_TIMEOUT=${2:-}; shift 2 ;;
    -h|--help) sed -n '2,29p' "$0"; exit 0 ;;
    *) echo "run-suite: 未知参数: $1" >&2; exit 2 ;;
  esac
done

for v in SUITE VARIANT ABI RID EFLAGS OUT_DIR; do
  [ -n "${!v}" ] || { echo "run-suite: 缺参数: $v" >&2; exit 2; }
done
case "$SUITE" in
  smoke|r2r) ;;
  *) echo "run-suite: --suite 必须是 smoke 或 r2r" >&2; exit 2 ;;
esac
if [ -n "$ROOTFS_IMAGE" ] && [ -n "$ROOTFS_TAR" ]; then
  echo "run-suite: --rootfs-image 与 --rootfs-tar 只能给一个" >&2; exit 2
fi
[ -n "$ROOTFS_IMAGE" ] || [ -n "$ROOTFS_TAR" ] || { echo "run-suite: 需要 --rootfs-image 或 --rootfs-tar" >&2; exit 2; }

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
ABI_PROBE_DIR="$REPO_ROOT/scripts/abi-probe"

if [ -n "$ARTIFACT_DIR" ]; then
  # artifact 可能保留 upload-artifact 的相对层级（Sdk/<ver>/...、build-info/...），递归查找
  mapfile -t _sdks < <(find "$ARTIFACT_DIR" -type f -name 'dotnet-sdk-*.tar.gz' | LC_ALL=C sort)
  mapfile -t _psas < <(find "$ARTIFACT_DIR" -type f -name 'Private.SourceBuilt.Artifacts.*.tar.gz' | LC_ALL=C sort)
  [ "${#_sdks[@]}" -eq 1 ] || { echo "::error::artifact-dir 里应恰好有 1 个 dotnet-sdk-*.tar.gz，实际 ${#_sdks[@]} 个" >&2; exit 2; }
  [ "${#_psas[@]}" -eq 1 ] || { echo "::error::artifact-dir 里应恰好有 1 个 Private.SourceBuilt.Artifacts.*.tar.gz，实际 ${#_psas[@]} 个" >&2; exit 2; }
  SDK_TAR=${_sdks[0]}
  PSA_TAR=${_psas[0]}
fi
[ -f "$SDK_TAR" ] || { echo "run-suite: SDK tar 不存在: ${SDK_TAR:-<空>}" >&2; exit 2; }
[ -f "$PSA_TAR" ] || { echo "run-suite: PSA tar 不存在: ${PSA_TAR:-<空>}" >&2; exit 2; }

# 基础环境检查：透明模式依赖的 binfmt handler 必须已经注册
if [ ! -e /proc/sys/fs/binfmt_misc/qemu-loongarch64 ]; then
  echo "::error::/proc/sys/fs/binfmt_misc/qemu-loongarch64 不存在 —— 先 sudo apt-get install -y qemu-user qemu-user-binfmt" >&2
  exit 2
fi
QEMU_BIN=$(command -v qemu-loongarch64 || true)
[ -n "$QEMU_BIN" ] || { echo "::error::找不到 qemu-loongarch64" >&2; exit 2; }
QEMU_VERSION=$("$QEMU_BIN" --version 2>&1 | head -1)

if [ "$(id -u)" -eq 0 ]; then
  as_root() { "$@"; }
else
  as_root() { sudo "$@"; }
fi

if [ -z "$WORK_DIR" ]; then
  WORK_DIR=$(mktemp -d "${RUNNER_TEMP:-/tmp}/sdk-test.XXXXXX")
else
  mkdir -p "$WORK_DIR"
fi
WORK_DIR=$(cd "$WORK_DIR" && pwd)
if [ -z "$SUITE_TIMEOUT" ]; then
  if [ "$SUITE" = "smoke" ]; then SUITE_TIMEOUT=1200; else SUITE_TIMEOUT=2400; fi
fi
mkdir -p "$OUT_DIR"
OUT_DIR=$(cd "$OUT_DIR" && pwd)

ROOTFS="$WORK_DIR/rootfs"
SDK_DIR="$WORK_DIR/sdk"
NUGET_DIR="$WORK_DIR/nuget"
GUEST_DIR="$WORK_DIR/guest"
HOST_LOGS="$WORK_DIR/host-logs"
mkdir -p "$SDK_DIR" "$NUGET_DIR" "$GUEST_DIR/test" "$GUEST_DIR/out/logs" "$HOST_LOGS"

GUEST_RC=1
GUEST_ELAPSED=0

kill_guest_procs() {
  [ -d "$ROOTFS" ] || return 0
  as_root env ROOTFS="$ROOTFS" bash -c '
    root=$ROOTFS
    for p in /proc/[0-9]*; do
      pid=${p#/proc/}
      [ "$pid" = "$$" ] && continue
      r=$(readlink "$p/root" 2>/dev/null || true)
      case "$r" in
        "$root"|"$root (deleted)") kill -9 "$pid" 2>/dev/null || true ;;
      esac
    done' 2>/dev/null || true
}

cleanup() {
  set +e
  if [ -d "$ROOTFS" ]; then
    kill_guest_procs
    for d in proc sys dev sdk nuget work; do
      as_root umount -l "$ROOTFS/$d" 2>/dev/null || true
    done
  fi
  if [ "$KEEP_WORK" != 1 ]; then
    as_root rm -rf "$WORK_DIR" 2>/dev/null || rm -rf "$WORK_DIR" 2>/dev/null || true
  else
    echo "保留工作目录：$WORK_DIR"
  fi
}
trap cleanup EXIT

finish_error() {
  echo "::error::$1" >&2
  exit "${2:-2}"
}

# ---------------------------------------------------------------- 解包 SDK ----
echo "解包 SDK：$(basename "$SDK_TAR")"
if ! tar -xzf "$SDK_TAR" -C "$SDK_DIR"; then
  finish_error "SDK tar 解包失败：$SDK_TAR"
fi
[ -x "$SDK_DIR/dotnet" ] || finish_error "SDK 解包后没有可执行的 dotnet：$SDK_DIR"
[ -d "$SDK_DIR/packs" ] || finish_error "SDK 解包后没有 packs/ 目录：$SDK_DIR"

# ------------------------------------------------------------ 解包 PSA nupkg ----
echo "解包 PSA nupkg：$(basename "$PSA_TAR")"
if ! tar -xzf "$PSA_TAR" -C "$NUGET_DIR" --wildcards '*.nupkg' 2>"$HOST_LOGS/psa-extract.err"; then
  finish_error "PSA tar 解包失败：$PSA_TAR（$(tail -1 "$HOST_LOGS/psa-extract.err")）"
fi
NPKG=$(find "$NUGET_DIR" -maxdepth 1 -name '*.nupkg' -type f | wc -l)
[ "$NPKG" -gt 0 ] || finish_error "PSA 里没有解出任何 *.nupkg：$PSA_TAR"
echo "PSA nupkg 数量：$NPKG"

# ---------------------------------------------------------------- 测试载荷 ----
cp "$SCRIPT_DIR/guest-suite.sh" "$GUEST_DIR/test/guest-suite.sh"
cp -a "$SCRIPT_DIR/hello" "$GUEST_DIR/test/hello"
cp -a "$ABI_PROBE_DIR" "$GUEST_DIR/test/probe"
if [ -n "$PROBE_DLL_DIR" ]; then
  [ -f "$PROBE_DLL_DIR/probe.dll" ] || finish_error "--probe-dll-dir 下没有 probe.dll：$PROBE_DLL_DIR"
  cp -a "$PROBE_DLL_DIR" "$GUEST_DIR/test/probe-prebuilt"
fi

# ------------------------------------------------------------- x64 feed-check ----
HOST_CHECKS="$GUEST_DIR/out/host-checks.tsv"
: > "$HOST_CHECKS"
if [ "$RUN_FEED_CHECK" = 1 ]; then
  DOTNET_X64=${DOTNET:-dotnet}
  fc_start=$(date +%s)
  fc_rc=1
  if ! command -v "$DOTNET_X64" >/dev/null 2>&1; then
    echo "FAIL: x64 dotnet 不可用（$DOTNET_X64）" > "$GUEST_DIR/out/logs/feed-check.log"
  else
    DOTNET="$DOTNET_X64" WORK_DIR="$HOST_LOGS/feed-check" \
      bash "$ABI_PROBE_DIR/feed-check.sh" --sdk-dir "$SDK_DIR" --feed "$NUGET_DIR" \
      > "$GUEST_DIR/out/logs/feed-check.log" 2>&1
    fc_rc=$?
  fi
  fc_el=$(( $(date +%s) - fc_start ))
  if [ "$fc_rc" -eq 0 ]; then
    printf 'feed-check\037pass\037%s\037from local PSA feed (%s nupkg)\n' "$fc_el" "$NPKG" >> "$HOST_CHECKS"
  else
    detail=$(tail -3 "$GUEST_DIR/out/logs/feed-check.log" | tr '\t\n\037' '   ' | head -c 300)
    printf 'feed-check\037fail\037%s\037rc=%s: %s\n' "$fc_el" "$fc_rc" "$detail" >> "$HOST_CHECKS"
  fi
  echo "feed-check rc=$fc_rc (${fc_el}s)"
fi

# ---------------------------------------------------------------- guest rootfs ----
mkdir -p "$ROOTFS"
echo "准备 rootfs：${ROOTFS_IMAGE:-$ROOTFS_TAR}"
if [ -n "$ROOTFS_IMAGE" ]; then
  if docker image inspect "$ROOTFS_IMAGE" >/dev/null 2>&1; then
    echo "本地已有 rootfs 镜像，跳过 pull"
  elif ! docker pull "$ROOTFS_IMAGE" > "$HOST_LOGS/rootfs-pull.log" 2>&1; then
    finish_error "docker pull $ROOTFS_IMAGE 失败（$(tail -1 "$HOST_LOGS/rootfs-pull.log")）"
  fi
  cid=$(docker create "$ROOTFS_IMAGE" /bin/true 2>"$HOST_LOGS/docker-create.err") || finish_error "docker create 失败：$(cat "$HOST_LOGS/docker-create.err")"
  if ! docker export "$cid" | as_root tar -x -C "$ROOTFS"; then
    docker rm -f "$cid" >/dev/null 2>&1 || true
    finish_error "docker export 导出 rootfs 失败"
  fi
  docker rm "$cid" >/dev/null 2>&1 || true
else
  if ! as_root tar -xzf "$ROOTFS_TAR" -C "$ROOTFS"; then
    finish_error "rootfs tar 解包失败：$ROOTFS_TAR"
  fi
fi

as_root mkdir -p "$ROOTFS/proc" "$ROOTFS/sys" "$ROOTFS/dev" "$ROOTFS/tmp" "$ROOTFS/work" "$ROOTFS/sdk" "$ROOTFS/nuget"
as_root chmod 1777 "$ROOTFS/tmp"

echo "挂载 /proc /sys /dev 与测试目录 …"
as_root mount -t proc proc "$ROOTFS/proc" || finish_error "mount proc 失败"
as_root mount -t sysfs sys "$ROOTFS/sys" || finish_error "mount sysfs 失败"
as_root mount --bind /dev "$ROOTFS/dev" || finish_error "mount /dev 失败"
as_root mount --bind "$SDK_DIR" "$ROOTFS/sdk" || finish_error "bind /sdk 失败"
as_root mount --bind "$NUGET_DIR" "$ROOTFS/nuget" || finish_error "bind /nuget 失败"
as_root mount --bind "$GUEST_DIR" "$ROOTFS/work" || finish_error "bind /work 失败"

# ---------------------------------------------------------------- 执行测试 ----
HOST_OS=$( ( . /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-unknown}" ) || echo unknown )
echo "开始执行 $SUITE：transparent 模式 / QEMU $QEMU_VERSION / $VARIANT ($ABI)"
guest_start=$(date +%s)
as_root timeout --kill-after=30 "$SUITE_TIMEOUT" env -i \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  HOME=/work/home \
  DOTNET_CLI_HOME=/work/dotnet-home \
  NUGET_PACKAGES=/work/pkgs \
  DOTNET_ROOT=/sdk \
  DOTNET_EnableWriteXorExecute=0 \
  DOTNET_gcServer=0 \
  DOTNET_gcConcurrent=0 \
  DOTNET_SYSTEM_GLOBALIZATION_INVARIANT="$INVARIANT" \
  DOTNET_CLI_TELEMETRY_OPTOUT=1 \
  DOTNET_NOLOGO=1 \
  DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1 \
  LANG=C.UTF-8 \
  chroot "$ROOTFS" /bin/bash /work/test/guest-suite.sh \
    --suite "$SUITE" --variant "$VARIANT" --abi "$ABI" --rid "$RID" \
    --eflags "$EFLAGS" --sdk-version "$SDK_VERSION" --out /work/out \
  > "$GUEST_DIR/out/logs/guest-console.log" 2>&1
GUEST_RC=$?
GUEST_ELAPSED=$(( $(date +%s) - guest_start ))
echo "guest 结束：rc=$GUEST_RC elapsed=${GUEST_ELAPSED}s"
kill_guest_procs

# ---------------------------------------------------------------- 汇总结果 ----
as_root chown -R "$(id -u):$(id -g)" "$GUEST_DIR/out" 2>/dev/null || true
rm -rf "$OUT_DIR"/*
mkdir -p "$OUT_DIR"
cp -a "$GUEST_DIR/out/." "$OUT_DIR/"

COMBINED="$OUT_DIR/.all-checks.tsv"
has_fail() { awk -F '\037' '$2 == "fail" { f=1 } END { exit (f ? 0 : 1) }' "$1"; }
: > "$COMBINED"
# host 检查（feed-check）放在最前面，便于一眼看到
if [ -s "$OUT_DIR/host-checks.tsv" ]; then cat "$OUT_DIR/host-checks.tsv" >> "$COMBINED"; fi
if [ -s "$OUT_DIR/checks.tsv" ]; then cat "$OUT_DIR/checks.tsv" >> "$COMBINED"; fi
if [ "$GUEST_RC" -eq 124 ] || [ "$GUEST_RC" -eq 137 ]; then
  printf 'suite-timeout\037fail\037%s\037guest 超时被终止（timeout=%ss）\n' "$GUEST_ELAPSED" "$SUITE_TIMEOUT" >> "$COMBINED"
elif [ "$GUEST_RC" -ne 0 ] && ! has_fail "$COMBINED"; then
  printf 'guest-suite\037fail\037%s\037guest rc=%s\n' "$GUEST_ELAPSED" "$GUEST_RC" >> "$COMBINED"
fi

OVERALL=pass
if [ "$GUEST_RC" -ne 0 ] || has_fail "$COMBINED"; then OVERALL=fail; fi

META_FILE="$OUT_DIR/meta.txt"
[ -f "$META_FILE" ] || : > "$META_FILE"
HOST_META="$OUT_DIR/.host-meta.txt"
cat > "$HOST_META" <<EOF
host_os=$HOST_OS
qemu_version=$QEMU_VERSION
rootfs_source=${ROOTFS_IMAGE:-$(basename "$ROOTFS_TAR")}
sdk_tar=$(basename "$SDK_TAR")
psa_tar=$(basename "$PSA_TAR")
psa_nupkg_count=$NPKG
guest_rc=$GUEST_RC
guest_elapsed_s=$GUEST_ELAPSED
suite_timeout_s=$SUITE_TIMEOUT
EOF
MERGED_META="$OUT_DIR/.meta-all.txt"
cat "$META_FILE" "$HOST_META" > "$MERGED_META"

meta_json=$(jq -R -s '
  split("\n") | map(select(length > 0) | split("=") | {(.[0]): (.[1:] | join("="))}) | add // {}
' "$MERGED_META")
checks_json=$(jq -R -s '
  split("\n") | map(select(length > 0) | split("\u001f")
    | {id: .[0], status: .[1], elapsed_s: ((.[2] // "0") | tonumber? // 0), detail: (.[3:] | join("\u001f"))})
' "$COMBINED")
stages_json="[]"
if [ -s "$OUT_DIR/r2r-stages.tsv" ]; then
  stages_json=$(jq -R -s '
    split("\n") | map(select(length > 0) | split("\u001f")
      | {stage: ((.[0] // "0") | tonumber? // 0), name: .[1],
         publish_status: .[2], publish_s: ((.[3] // "0") | tonumber? // 0),
         run_status: .[4], run_s: ((.[5] // "0") | tonumber? // 0),
         size: ((.[6] // "0") | tonumber? // 0), eflags: .[7], interp: .[8],
         notes: (.[9:] | join("\u001f"))})
  ' "$OUT_DIR/r2r-stages.tsv")
fi

jq -n \
  --arg suite "$SUITE" --arg variant "$VARIANT" --arg abi "$ABI" --arg rid "$RID" \
  --arg eflags_expected "$EFLAGS" --arg status "$OVERALL" \
  --argjson meta "$meta_json" --argjson checks "$checks_json" --argjson r2r "$stages_json" \
  '{suite: $suite, variant: $variant, abi: $abi, rid: $rid,
    eflags_expected: $eflags_expected, status: $status,
    meta: $meta, checks: $checks, r2r: $r2r}' > "$OUT_DIR/result.json"

# ---------------------------------------------------------------- 生成报告 ----
icon() { case "$1" in pass) echo "✅" ;; fail) echo "❌" ;; skip) echo "➖" ;; *) echo "❓" ;; esac; }
{
  echo "## ${SUITE} 测试 · ${VARIANT} / ${ABI}"
  echo
  echo "- rootfs：\`${ROOTFS_IMAGE:-$(basename "$ROOTFS_TAR")}\`"
  echo "- QEMU：\`${QEMU_VERSION}\`（透明模式）"
  echo "- SDK：\`$(basename "$SDK_TAR")\`　PSA：\`$(basename "$PSA_TAR")\`（${NPKG} 个 nupkg 本地 feed）"
  echo "- runner：${HOST_OS}；guest：$(grep '^guest_os=' "$MERGED_META" | head -1 | cut -d= -f2-)"
  echo "- SDK 版本：$(grep '^sdk_version_actual=' "$MERGED_META" | head -1 | cut -d= -f2-)　TFM：$(grep '^tfm=' "$MERGED_META" | head -1 | cut -d= -f2-)　运行时：$(grep '^runtime_version=' "$MERGED_META" | head -1 | cut -d= -f2-)"
  echo
  echo "### 检查结果"
  echo
  echo "| | 检查 | 耗时 | 说明 |"
  echo "| --- | --- | --- | --- |"
  while IFS=$'\x1f' read -r id st el detail; do
    [ -n "${id:-}" ] || continue
    detail=${detail//|/\\|}
    printf '| %s | `%s` | %ss | %s |\n' "$(icon "$st")" "$id" "$el" "$detail"
  done < "$COMBINED"

  if [ -s "$OUT_DIR/r2r-stages.tsv" ]; then
    echo
    echo "### r2r 发布组合"
    echo
    echo "| # | 组合 | publish | 耗时 | 运行 | 耗时 | 产物大小 | e_flags | 解释器 | 备注 |"
    echo "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
    while IFS=$'\x1f' read -r stage name pst psec rst rsec size ef ip notes; do
      [ -n "${stage:-}" ] || continue
      notes=${notes//|/\\|}
      printf '| %s | `%s` | %s %s | %ss | %s %s | %ss | %s B | `%s` | `%s` | %s |\n' \
        "$stage" "$name" "$(icon "$pst")" "$pst" "$psec" "$(icon "$rst")" "$rst" "$rsec" "$size" "$ef" "$ip" "$notes"
    done < "$OUT_DIR/r2r-stages.tsv"
  fi

  echo
  echo "### 结论"
  echo
  if [ "$OVERALL" = "pass" ]; then
    echo "**通过**（guest rc=0，耗时 ${GUEST_ELAPSED}s）。"
  else
    echo "**未通过**（guest rc=${GUEST_RC}，耗时 ${GUEST_ELAPSED}s）。完整日志见 artifact 的 \`logs/\`。"
  fi
} > "$OUT_DIR/report.md"

rm -f "$COMBINED" "$MERGED_META" "$HOST_META" "$OUT_DIR/.all-checks.tsv.tmp" 2>/dev/null || true
cat "$OUT_DIR/report.md"

if [ "$OVERALL" = "pass" ]; then exit 0; else exit 1; fi

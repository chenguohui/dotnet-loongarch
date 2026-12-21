#!/usr/bin/env bash
# ============================================================================
# guest-suite.sh —— 在 guest rootfs 内（chroot + binfmt 透明模式）执行测试
#
# 由 run-suite.sh 通过 chroot 调起；本脚本不假设网络可用：
#   /sdk     被测 SDK（解包后的根目录，bind mount）
#   /nuget   PSA 解压出的 nupkg 平铺目录（本地 NuGet source，bind mount）
#   /work    可写工作目录（test/ 为测试载荷，out/ 为输出，logs/ 为日志）
#
# suite=smoke：dotnet --version / --info、单文件自包含发布并运行、abi-probe 7 模式
# suite=r2r  ：4 个发布组合（见 STAGES），逐阶段断言 publish + 运行输出 + ELF
#
# 输出（写入 --out 指定的目录，默认 /work/out）：
#   checks.tsv        id \t status \t elapsed_s \t detail
#   r2r-stages.tsv    stage \t name \t publish_status \t publish_s \
#                     run_status \t run_s \t size \t eflags \t interp \t notes
#   meta.txt          key=value（SDK/运行时/TFM/RID/guest 发行版等）
#   logs/*.log        每个检查/阶段的完整日志
#
# 退出码：0 = 全部检查通过；1 = 有检查失败；2 = 参数/环境错误
# ============================================================================
set -uo pipefail

SUITE=""
VARIANT=""
ABI=""
RID=""
EFLAGS=""
SDK_VERSION_EXPECTED=""
OUT="/work/out"

while [ $# -gt 0 ]; do
  case "$1" in
    --suite)       SUITE=${2:-};              shift 2 ;;
    --variant)     VARIANT=${2:-};            shift 2 ;;
    --abi)         ABI=${2:-};                shift 2 ;;
    --rid)         RID=${2:-};                shift 2 ;;
    --eflags)      EFLAGS=${2:-};             shift 2 ;;
    --sdk-version) SDK_VERSION_EXPECTED=${2:-}; shift 2 ;;
    --out)         OUT=${2:-};                shift 2 ;;
    *) echo "guest-suite: 未知参数: $1" >&2; exit 2 ;;
  esac
done

for v in SUITE VARIANT ABI RID EFLAGS; do
  [ -n "${!v}" ] || { echo "guest-suite: 缺参数: $v" >&2; exit 2; }
done
case "$SUITE" in
  smoke|r2r) ;;
  *) echo "guest-suite: --suite 必须是 smoke 或 r2r（实际：$SUITE）" >&2; exit 2 ;;
esac
EFLAGS=$(printf '%s' "$EFLAGS" | tr 'A-Z' 'a-z')

export LC_ALL=C
export DOTNET_ROOT=${DOTNET_ROOT:-/sdk}
export PATH="/sdk:$PATH"
export HOME=${HOME:-/work/home}
export DOTNET_CLI_HOME=${DOTNET_CLI_HOME:-/work/dotnet-home}
export NUGET_PACKAGES=${NUGET_PACKAGES:-/work/pkgs}
export DOTNET_EnableWriteXorExecute=${DOTNET_EnableWriteXorExecute:-0}
export DOTNET_gcServer=${DOTNET_gcServer:-0}
export DOTNET_gcConcurrent=${DOTNET_gcConcurrent:-0}
export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=${DOTNET_SYSTEM_GLOBALIZATION_INVARIANT:-1}
export DOTNET_CLI_TELEMETRY_OPTOUT=1
export DOTNET_NOLOGO=1
export DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
ulimit -c 0 2>/dev/null || true

mkdir -p "$OUT/logs" "$HOME" "$DOTNET_CLI_HOME" "$NUGET_PACKAGES" /tmp
chmod 1777 /tmp 2>/dev/null || true

CHECKS="$OUT/checks.tsv"
STAGES="$OUT/r2r-stages.tsv"
META="$OUT/meta.txt"
: > "$CHECKS"
: > "$STAGES"
: > "$META"

sanitize() { printf '%s' "$1" | tr '\t\n\037' '   ' | head -c 400; }

OVERALL_FAIL=0
record_check() {   # id status elapsed detail
  local id=$1 st=$2 el=$3 detail
  detail=$(sanitize "${4:-}")
  printf '%s\037%s\037%s\037%s\n' "$id" "$st" "$el" "$detail" >> "$CHECKS"
  [ "$st" = "fail" ] && OVERALL_FAIL=1
  printf '### check %-28s %-4s %4ss %s\n' "$id" "$st" "$el" "$detail"
}

record_stage() {   # stage name pub_status pub_s run_status run_s size eflags interp notes
  local notes
  notes=$(sanitize "${10:-}")
  printf '%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n' \
    "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "$notes" >> "$STAGES"
}

LAST_RC=0
LAST_ELAPSED=0
run_capture() {    # log timeout_s cmd...
  local log=$1 to=$2; shift 2
  local s e
  s=$(date +%s)
  # 只用 POSIX 兼容用法：alpine 的 busybox timeout 不支持 GNU 的 --kill-after
  timeout "$to" "$@" > "$log" 2>&1
  LAST_RC=$?
  e=$(date +%s)
  LAST_ELAPSED=$((e - s))
}

elf_flags() { LC_ALL=C readelf -h "$1" 2>/dev/null | sed -n 's/^ *Flags: *//p' | sed 's/,.*//' | tr 'A-Z' 'a-z'; }
elf_interp() { LC_ALL=C readelf -l "$1" 2>/dev/null | sed -n 's|.*Requesting program interpreter: \(.*\)\]|\1|p' | head -1; }
file_size() { stat -c %s "$1" 2>/dev/null || echo 0; }

# ELF 检查：e_flags 必须等于期望值；解释器只按 libc 家族判断（glibc vs musl），
# 与 docs/abi-calibration.md / selfcheck-release.sh 的判据一致。
CHECK_EFLAGS=""
CHECK_INTERP=""
elf_check() {
  local f=$1 fl ip want_musl=0
  case "$RID" in *musl*) want_musl=1 ;; esac
  [ -f "$f" ] || return 1
  fl=$(elf_flags "$f")
  ip=$(elf_interp "$f")
  CHECK_EFLAGS=$fl
  CHECK_INTERP=$ip
  [ -n "$fl" ] || return 1
  [ "$fl" = "$EFLAGS" ] || return 1
  if [ -n "$ip" ]; then
    if [ "$want_musl" -eq 1 ]; then
      case "$ip" in *ld-musl*) ;; *) return 1 ;; esac
    else
      case "$ip" in *ld-musl*) return 1 ;; *) ;; esac
    fi
  fi
  return 0
}

make_project() {   # dest_dir
  local d=$1
  rm -rf "$d"
  mkdir -p "$d"
  cp /work/test/hello/Program.cs /work/test/hello/hello.csproj "$d"/
  sed -i "s/__TFM__/${TFM}/g" "$d/hello.csproj"
}

find_published_exe() {   # project_dir
  find "$1/bin/Release" -type f -path '*/publish/hello' 2>/dev/null | head -1
}

# ---------------------------------------------------------------- 环境准备 ----
if [ ! -x /sdk/dotnet ]; then
  record_check sdk-binary fail 0 "/sdk/dotnet 不存在或不可执行"
  exit 1
fi
if ! ls /nuget/*.nupkg >/dev/null 2>&1; then
  record_check nuget-feed fail 0 "/nuget 下没有 nupkg（PSA 解压失败？）"
fi

# NuGet 只认本地 PSA feed；写到项目祖先目录、HOME 和 SDK 根目录（与调研 harness 一致）
write_nuget_config() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="psa-local" value="/nuget" />
  </packageSources>
</configuration>
EOF
}
write_nuget_config /work/NuGet.Config
write_nuget_config "$HOME/.nuget/NuGet/NuGet.Config"
write_nuget_config /sdk/NuGet.Config 2>/dev/null || true

dotnet=/sdk/dotnet
RUNTIME_VER=$(ls -d /sdk/shared/Microsoft.NETCore.App/*/ 2>/dev/null | sed 's#/$##' | sort -V | tail -1 | xargs -r basename)
if [ -z "$RUNTIME_VER" ]; then
  record_check runtime-detect fail 0 "/sdk/shared/Microsoft.NETCore.App/* 不存在"
  exit 1
fi
RUNTIME_MAJOR=${RUNTIME_VER%%.*}
TFM="net${RUNTIME_MAJOR}.0"
GUEST_OS=$( ( . /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-unknown}" ) || echo unknown )

cat >> "$META" <<EOF
suite=$SUITE
variant=$VARIANT
abi=$ABI
rid=$RID
eflags_expected=$EFLAGS
sdk_version_expected=$SDK_VERSION_EXPECTED
runtime_version=$RUNTIME_VER
runtime_major=$RUNTIME_MAJOR
tfm=$TFM
guest_os=$GUEST_OS
sdk_dir=/sdk
EOF

# --------------------------------------------------------------- SDK 基础 ----
run_capture "$OUT/logs/sdk-version.log" 120 "$dotnet" --version
SDK_VERSION_ACTUAL=$(tr -d '\r' < "$OUT/logs/sdk-version.log" | sed '/^[[:space:]]*$/d' | tail -1)
if [ "$LAST_RC" -ne 0 ]; then
  record_check sdk-version fail "$LAST_ELAPSED" "rc=$LAST_RC out=$(tail -1 "$OUT/logs/sdk-version.log")"
elif [ -n "$SDK_VERSION_EXPECTED" ] && [ "$SDK_VERSION_ACTUAL" != "$SDK_VERSION_EXPECTED" ]; then
  record_check sdk-version fail "$LAST_ELAPSED" "实际 $SDK_VERSION_ACTUAL，期望 $SDK_VERSION_EXPECTED"
else
  record_check sdk-version pass "$LAST_ELAPSED" "version=$SDK_VERSION_ACTUAL"
fi
echo "sdk_version_actual=$SDK_VERSION_ACTUAL" >> "$META"

if [ "$SUITE" = "smoke" ]; then
  run_capture "$OUT/logs/dotnet-info.log" 120 "$dotnet" --info
  info_rc=$LAST_RC
  info_el=$LAST_ELAPSED
  rid_actual=$(grep -m1 -E '^[[:space:]]*RID:' "$OUT/logs/dotnet-info.log" | sed 's/^[[:space:]]*RID:[[:space:]]*//' | tr -d '\r' || true)
  if [ "$info_rc" -ne 0 ]; then
    record_check dotnet-info fail "$info_el" "rc=$info_rc"
  elif [ "$rid_actual" != "$RID" ]; then
    record_check dotnet-info fail "$info_el" "RID 实际 '$rid_actual'，期望 '$RID'"
  else
    record_check dotnet-info pass "$info_el" "RID=$rid_actual runtime=$RUNTIME_VER"
  fi
  echo "rid_actual=$rid_actual" >> "$META"

  # ---- smoke: 单文件自包含发布 + 运行 ----
  proj=/work/hello-smoke
  make_project "$proj"
  run_capture "$OUT/logs/hello-publish.log" 600 \
    bash -c "cd '$proj' && exec '$dotnet' publish -c Release -p:PublishSingleFile=true -p:SelfContained=true --nologo"
  pub_rc=$LAST_RC; pub_el=$LAST_ELAPSED
  exe=$(find_published_exe "$proj")
  if [ "$pub_rc" -ne 0 ]; then
    record_check hello-publish fail "$pub_el" "publish rc=$pub_rc: $(grep -iE 'error|exception|fatal' "$OUT/logs/hello-publish.log" | head -1)"
  elif [ -z "$exe" ] || [ ! -x "$exe" ]; then
    record_check hello-publish fail "$pub_el" "publish rc=0 但找不到 publish/hello"
  elif ! elf_check "$exe"; then
    record_check hello-publish fail "$pub_el" "ELF 检查失败：e_flags=$CHECK_EFLAGS 期望=$EFLAGS；interp=$CHECK_INTERP rid=$RID"
  else
    record_check hello-publish pass "$pub_el" "size=$(file_size "$exe") e_flags=$CHECK_EFLAGS interp=$CHECK_INTERP"
  fi

  if [ -n "$exe" ] && [ -x "$exe" ]; then
    run_capture "$OUT/logs/hello-run.log" 90 "$exe"
    if [ "$LAST_RC" -ne 0 ]; then
      record_check hello-run fail "$LAST_ELAPSED" "rc=$LAST_RC"
    elif grep -qxF 'Hello, World!' "$OUT/logs/hello-run.log"; then
      record_check hello-run pass "$LAST_ELAPSED" "output=Hello, World!"
    else
      record_check hello-run fail "$LAST_ELAPSED" "输出不符: $(head -1 "$OUT/logs/hello-run.log")"
    fi
  else
    record_check hello-run skip 0 "publish 未产出可执行文件"
  fi

  # ---- smoke: abi-probe（旧分支迁移；优先用 runner 上预编译的 IL，退化时在 guest 内编译）----
  probe_dir=/work/test/probe
  probe_dll=""
  if [ -f /work/test/probe-prebuilt/probe.dll ]; then
    probe_dll=/work/test/probe-prebuilt/probe.dll
    echo "probe_build=prebuilt" >> "$META"
  else
    rm -rf /work/probe-build
    cp -a "$probe_dir" /work/probe-build
    run_capture "$OUT/logs/probe-build.log" 300 \
      bash -c "cd /work/probe-build && exec '$dotnet' build -c Release -p:ProbeTfm=$TFM --nologo -v q"
    if [ "$LAST_RC" -eq 0 ]; then
      probe_dll=/work/probe-build/bin/Release/$TFM/probe.dll
      record_check probe-build pass "$LAST_ELAPSED" "guest 内编译 probe IL（TFM=$TFM）"
      echo "probe_build=guest" >> "$META"
    else
      record_check probe-build fail "$LAST_ELAPSED" "rc=$LAST_RC: $(grep -iE 'error|exception|fatal' "$OUT/logs/probe-build.log" | head -1)"
    fi
  fi
  if [ -n "$probe_dll" ] && [ -f "$probe_dll" ]; then
    export PROBE_DIR="$probe_dir"
    export PROBE_DLL="$probe_dll"
    export EXPECT_RID="$RID"
    export PROBE_MODES=${PROBE_MODES:-hello float nre nre-unhandled so threads io}
    export MODE_TIMEOUT=${MODE_TIMEOUT:-120}
    export BUILD_TIMEOUT=${BUILD_TIMEOUT:-300}
    run_capture "$OUT/logs/probe.log" 900 /bin/bash "$probe_dir/run-suite.sh"
    probe_rc=$LAST_RC; probe_el=$LAST_ELAPSED
    if [ "$probe_rc" -eq 0 ] && grep -q '^### RESULT=pass' "$OUT/logs/probe.log"; then
      record_check probe pass "$probe_el" "modes=$PROBE_MODES"
    else
      record_check probe fail "$probe_el" "rc=$probe_rc: $(grep -E '^(FAIL|### RESULT)' "$OUT/logs/probe.log" | tr '\n' ' ' | head -c 240)"
    fi
  else
    record_check probe skip 0 "没有可用的 probe.dll"
  fi
fi

if [ "$SUITE" = "r2r" ]; then
  # 与旧 ~/hello10/r2r.sh 的 4 个组合一一对应
  STAGE_NAMES=(
    "SF+SC"
    "FDD+R2R"
    "SF+SC+R2R"
    "SF+SC+R2R+Trimmed"
  )
  STAGE_PROPS=(
    "-p:PublishSingleFile=true -p:SelfContained=true"
    "-p:PublishReadyToRun=true"
    "-p:PublishSingleFile=true -p:SelfContained=true -p:PublishReadyToRun=true"
    "-p:PublishSingleFile=true -p:SelfContained=true -p:PublishReadyToRun=true -p:PublishTrimmed=true"
  )

  for n in 1 2 3 4; do
    name=${STAGE_NAMES[$((n-1))]}
    props=${STAGE_PROPS[$((n-1))]}
    proj="/work/r2r/stage$n"
    make_project "$proj"
    pub_log="$OUT/logs/r2r-stage$n-publish.log"
    run_capture "$pub_log" 600 \
      bash -c "cd '$proj' && exec '$dotnet' publish -c Release $props --nologo"
    pub_rc=$LAST_RC; pub_el=$LAST_ELAPSED
    pub_st=pass
    notes=""
    if [ "$pub_rc" -ne 0 ]; then
      pub_st=fail
      notes=$(grep -iE 'error|exception|fatal error' "$pub_log" | head -1)
      record_check "r2r-stage${n}-publish" fail "$pub_el" "rc=$pub_rc: $notes"
      record_stage "$n" "$name" "$pub_st" "$pub_el" skip 0 0 "" "" "$notes"
      continue
    fi
    record_check "r2r-stage${n}-publish" pass "$pub_el" "props=$props"

    exe=$(find_published_exe "$proj")
    if [ -z "$exe" ] || [ ! -x "$exe" ]; then
      record_check "r2r-stage${n}-run" fail 0 "publish rc=0 但找不到 publish/hello"
      record_stage "$n" "$name" "$pub_st" "$pub_el" fail 0 0 "" "" "artifact missing"
      continue
    fi
    size=$(file_size "$exe")
    if ! elf_check "$exe"; then
      record_check "r2r-stage${n}-run" fail 0 "ELF 检查失败：e_flags=$CHECK_EFLAGS 期望=$EFLAGS；interp=$CHECK_INTERP"
      record_stage "$n" "$name" "$pub_st" "$pub_el" fail 0 "$size" "$CHECK_EFLAGS" "$CHECK_INTERP" "elf mismatch"
      continue
    fi
    run_capture "$OUT/logs/r2r-stage$n-run.log" 90 "$exe"
    run_rc=$LAST_RC; run_el=$LAST_ELAPSED
    if [ "$run_rc" -ne 0 ]; then
      record_check "r2r-stage${n}-run" fail "$run_el" "rc=$run_rc"
      record_stage "$n" "$name" "$pub_st" "$pub_el" fail "$run_el" "$size" "$CHECK_EFLAGS" "$CHECK_INTERP" "run rc=$run_rc"
    elif ! grep -qxF 'Hello, World!' "$OUT/logs/r2r-stage$n-run.log"; then
      record_check "r2r-stage${n}-run" fail "$run_el" "输出不符: $(head -1 "$OUT/logs/r2r-stage$n-run.log")"
      record_stage "$n" "$name" "$pub_st" "$pub_el" fail "$run_el" "$size" "$CHECK_EFLAGS" "$CHECK_INTERP" "bad output"
    else
      record_check "r2r-stage${n}-run" pass "$run_el" "size=$size e_flags=$CHECK_EFLAGS interp=$CHECK_INTERP"
      record_stage "$n" "$name" "$pub_st" "$pub_el" pass "$run_el" "$size" "$CHECK_EFLAGS" "$CHECK_INTERP" ""
    fi
  done
fi

if [ "$OVERALL_FAIL" -eq 0 ]; then
  echo "### GUEST_SUITE=$SUITE RESULT=pass"
  exit 0
else
  echo "### GUEST_SUITE=$SUITE RESULT=fail"
  exit 1
fi

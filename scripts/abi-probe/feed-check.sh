#!/bin/sh
# ============================================================================
# feed-check.sh —— 验证「nupkg 源里的包真能被消费者还原」
#
# 为什么在 x64 runner 上做，而不是在被测镜像里「用被测 SDK 自包含发布一遍」：
#   1. 被测 SDK 自带的 packs/ 里就有这几个 RID 包（实测确认），拿它自己发布
#      永远走不到 feed —— 那是假通过；
#   2. ABI1.0 的 SDK 在被测镜像里连 MSBuild 都起不来（老世界信号 ABI，见
#      docs/abi-calibration.md 发现 1），做不了还原。
#   而「feed 里有没有这些包」与运行时架构无关，x64 上换个 SDK 就能判。
#
# 判据：把被测 SDK 的 packs/ 下**全部** RID 专有包（id 与版本都从 SDK 里读出来，
#       不写死版本号）声明成 PackageDownload，只留指定的 feed（本地 PSA 解压目录或
#       龙芯远程 feed）作为源，用全新的 packages 目录还原一遍。还原成功即证明这批
#       包能从该源完整取到；PackageDownload 不受 TFM 兼容性约束。
#
# 关于 HTTP：当 --feed 是 http(s) URL 时，龙芯 feed 的服务索引把 PackageBaseAddress
#       公布成 http://（nginx 再 301 到 https），而 NuGet 9.0.2xx 起默认拒绝 HTTP
#       资源端点（NU1302）。消费者要还原就必须给该源加 allowInsecureConnections="true"
#       —— 这里如实照做。本地目录 feed（sdk-test 使用的 PSA 解压目录）不需要该属性。
#
# 用法（x64 runner 上）：
#   scripts/abi-probe/feed-check.sh --sdk-dir <被测 SDK 目录> --feed <本地目录或 URL>
#
# 环境变量：
#   DOTNET   x64 SDK 的 dotnet 可执行文件（默认走 PATH 上的 dotnet）
#   WORK_DIR 临时目录（默认 mktemp 一个）
#
# 输出格式与 run-suite.sh 一致（### 锚点 + ### RESULT），便于跨组合 diff。
# ============================================================================
set -u

DOTNET=${DOTNET:-dotnet}
SDK_DIR=''
FEED=''
while [ $# -gt 0 ]; do
  case "$1" in
    --sdk-dir) SDK_DIR=${2:?}; shift 2 ;;
    --feed)    FEED=${2:?}; shift 2 ;;
    -h|--help) sed -n '2,38p' "$0"; exit 0 ;;
    *)         break ;;
  esac
done
[ -n "$SDK_DIR" ] || { echo "必须给 --sdk-dir（-h 看用法）" >&2; exit 2; }
[ -n "$FEED" ]    || { echo "必须给 --feed（-h 看用法）" >&2; exit 2; }
[ -d "$SDK_DIR/packs" ] || { echo "### ERROR: $SDK_DIR/packs 不存在"; exit 90; }
command -v "$DOTNET" >/dev/null 2>&1 || { echo "### ERROR: $DOTNET 不可用（x64 SDK 没装？）"; exit 90; }

status=0
note() { printf '%s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; status=1; }

# TFM 只用来给还原图一个落脚点：ref pack 用 runner 上这个 SDK **自带**的，
# 所以只需要和 runner SDK 的主版本一致，与被测 SDK 的版本无关（PackageDownload
# 不受 TFM 兼容性约束，这正是它能跨版本断言 RID 包的原因）。
RUNNER_VER=$("$DOTNET" --version 2>/dev/null)
[ -n "$RUNNER_VER" ] || { echo "### ERROR: 取不到 runner SDK 版本"; exit 90; }
TFM="net${RUNNER_VER%%.*}.0"
note "### runner_sdk=$RUNNER_VER tfm=$TFM"

WORK_DIR=${WORK_DIR:-$(mktemp -d)}
PKGS="$WORK_DIR/pkgs"
mkdir -p "$WORK_DIR" || exit 90
note "### work=$WORK_DIR（失败时 restore.log 在这里，不自动删）"

# 从被测 SDK 的 packs/ 里读出 RID 专有包（id 与目录名 = 包 id，子目录名 = 版本）
PROJ="$WORK_DIR/feed-check.csproj"
{
  echo '<Project Sdk="Microsoft.NET.Sdk">'
  echo '  <PropertyGroup>'
  printf '    <TargetFramework>%s</TargetFramework>\n' "$TFM"
  echo '    <EnableDefaultItems>false</EnableDefaultItems>'
  echo '    <GenerateAssemblyInfo>false</GenerateAssemblyInfo>'
  echo '  </PropertyGroup>'
  echo '  <ItemGroup>'
} > "$PROJ"

NPKG=0
for p in "$SDK_DIR"/packs/*loongarch64*; do
  [ -d "$p" ] || continue
  id=$(basename "$p")
  # 同一个包目录下只会有一个版本；若出现多个，取最大的那个并说明
  ver=$(ls "$p" 2>/dev/null | sort -V | tail -1)
  [ -n "$ver" ] || { fail "$id 下没有版本目录"; continue; }
  nver=$(ls "$p" 2>/dev/null | wc -l)
  [ "$nver" -eq 1 ] || note "### 注意 $id 下有 $nver 个版本目录，取 $ver"
  printf '    <PackageDownload Include="%s" Version="[%s]" />\n' "$id" "$ver" >> "$PROJ"
  note "### pkg $id $ver"
  NPKG=$((NPKG + 1))
done
{
  echo '  </ItemGroup>'
  echo '</Project>'
} >> "$PROJ"

[ "$NPKG" -gt 0 ] || { echo "### ERROR: $SDK_DIR/packs 下没有 *loongarch64* 包"; exit 90; }
note "### feed=$FEED packages=$NPKG"

# 只给这一个源 + 全新的 packages 目录 + 不用 HTTP 缓存：
# 「还原成功」才等价于「包真的从该源下来了」。
# 源必须写成 NuGet.Config（-s 给不了 allowInsecureConnections）—— 见文件头关于
# http 资源端点的说明。--configfile 会**只**用这一份配置，天然隔离掉用户级源。
CFG="$WORK_DIR/NuGet.Config"
case "$FEED" in
  http://*|https://*) EXTRA=' allowInsecureConnections="true"' ;;
  *)                  EXTRA='' ;;
esac
cat > "$CFG" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="source" value="$FEED"$EXTRA />
  </packageSources>
</configuration>
EOF

"$DOTNET" restore "$PROJ" --configfile "$CFG" --packages "$PKGS" --no-cache -v q > "$WORK_DIR/restore.log" 2>&1
rc=$?
echo "### restore_rc=$rc"
if [ "$rc" -ne 0 ]; then
  echo "--- restore 输出末尾 20 行 ---"; tail -20 "$WORK_DIR/restore.log"
  fail "从 $FEED 还原失败"
else
  # 再逐个确认包确实落地（restore 成功但包没下来是不可能的，这里是兜底断言）。
  # 注意：NuGet 的全局包目录名是**小写**的，包 id 本身是混合大小写 —— 查目录要先转小写。
  for p in "$SDK_DIR"/packs/*loongarch64*; do
    [ -d "$p" ] || continue
    id=$(basename "$p"); ver=$(ls "$p" 2>/dev/null | sort -V | tail -1)
    lc=$(printf '%s' "$id" | tr 'A-Z' 'a-z')
    if [ -d "$PKGS/$lc/$ver" ]; then
      note "  OK   $id $ver"
    else
      fail "$id $ver 还原后不在 $PKGS 里"
    fi
  done
fi

if [ "$status" -eq 0 ]; then echo "### RESULT=pass"; else echo "### RESULT=fail"; fi
exit "$status"

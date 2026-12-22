#!/usr/bin/env bash
# ============================================================================
# resolve-assets.sh —— 从 VMR 的 artifacts/assets 目录解析本变体的唯一产物路径
#
# 供 build-sdk.yml 调用；结果写入 $GITHUB_OUTPUT：
#   sdk_file / psa_file / runtime_file / aspnetcore_file
#
# 校验：
#   * SDK / PSA 各恰好一份（10/11/12 在 Release/Sdk/<ver>/ 下，9 在 Release/ 下）
#   * 文件名后缀必须匹配本变体 RID；给了 --expected-sdk-version 时还必须精确匹配
#   * runtime_tarballs=true 时 dotnet-runtime / aspnetcore-runtime 各恰好一份且 RID 相符
# ============================================================================
set -euo pipefail

ROOT="" RID="" VARIANT="" EXPECTED_SDK_VERSION="" RUNTIME_TARBALLS="false"
while [ $# -gt 0 ]; do
  case "$1" in
    --assets-root)          ROOT=${2:-};                 shift 2 ;;
    --rid)                  RID=${2:-};                  shift 2 ;;
    --variant)              VARIANT=${2:-};              shift 2 ;;
    --expected-sdk-version) EXPECTED_SDK_VERSION=${2:-}; shift 2 ;;
    --runtime-tarballs)     RUNTIME_TARBALLS=${2:-};     shift 2 ;;
    *) echo "resolve-assets: 未知参数: $1" >&2; exit 2 ;;
  esac
done
[ -d "$ROOT" ] || { echo "::error::assets 目录不存在: ${ROOT:-<空>}" >&2; exit 2; }
[ -n "$RID" ] && [ -n "$VARIANT" ] || { echo "resolve-assets: 缺 --rid / --variant" >&2; exit 2; }

pick_unique() {   # label pattern -> 唯一文件路径（不唯一直接失败）
  local label=$1 pattern=$2
  local -a found=()
  mapfile -t found < <(compgen -G "$pattern" || true)
  if [ "${#found[@]}" -ne 1 ]; then
    echo "::error::${label}: ${pattern} 应匹配到唯一一份，实际 ${#found[@]} 份" >&2
    printf '  %s\n' "${found[@]:-<无>}" >&2
    return 1
  fi
  printf '%s' "${found[0]}"
}

sdk_pattern="$ROOT/Release/Sdk/*/dotnet-sdk-*.tar.gz"
compgen -G "$sdk_pattern" >/dev/null || sdk_pattern="$ROOT/Release/dotnet-sdk-*.tar.gz"
sdk_file=$(pick_unique "SDK 产物" "$sdk_pattern")

psa_pattern="$ROOT/Release/Sdk/*/Private.SourceBuilt.Artifacts.*.tar.gz"
compgen -G "$psa_pattern" >/dev/null || psa_pattern="$ROOT/Release/Private.SourceBuilt.Artifacts.*.tar.gz"
psa_file=$(pick_unique "SourceBuilt 产物" "$psa_pattern")

got_sdk=$(basename "$sdk_file")
case "$got_sdk" in
  *-"$RID".tar.gz) ;;
  *) echo "::error::SDK 产物 RID 不符：$(basename "$sdk_file")（期望 RID=$RID）" >&2; exit 1 ;;
esac
if [ -n "$EXPECTED_SDK_VERSION" ]; then
  want="dotnet-sdk-${EXPECTED_SDK_VERSION}-${RID}.tar.gz"
  if [ "$got_sdk" != "$want" ]; then
    echo "::error::本变体（$VARIANT，rid=$RID）应产出 $want，实际是 ${got_sdk} —— 构建命令给的目标 RID 不对？" >&2
    exit 1
  fi
fi
case "$(basename "$psa_file")" in
  *."$RID".tar.gz) ;;
  *) echo "::error::SourceBuilt 产物 RID 不符：$(basename "$psa_file")（期望 RID=$RID）" >&2; exit 1 ;;
esac

echo "SDK 产物:        $sdk_file"
echo "SourceBuilt 产物: $psa_file"

runtime_file=""
aspnetcore_file=""
runtime_asset() {   # dir_prefix file_prefix out_var
  local prefix=$1 name=$2 var=$3
  local glob="$ROOT/Release/${prefix}/*/${name}-[0-9]*.tar.gz"
  local -a found=()
  mapfile -t found < <(compgen -G "$glob" || true)
  if [ "${#found[@]}" -ne 1 ]; then
    echo "::error::$glob 应匹配到唯一一份，实际 ${#found[@]} 份 —— 上游产物布局变了？" >&2
    return 1
  fi
  case "${found[0]}" in
    *-"$RID".tar.gz) ;;
    *) echo "::error::$name 产物的 RID 与 $RID 不符：$(basename "${found[0]}")" >&2; return 1 ;;
  esac
  printf -v "$var" '%s' "${found[0]}"
  echo "运行时产物: ${found[0]}"
}

if [ "$RUNTIME_TARBALLS" = "true" ]; then
  runtime_asset Runtime dotnet-runtime runtime_file
  runtime_asset aspnetcore/Runtime aspnetcore-runtime aspnetcore_file
fi

{
  echo "sdk_file=$sdk_file"
  echo "psa_file=$psa_file"
  echo "runtime_file=$runtime_file"
  echo "aspnetcore_file=$aspnetcore_file"
} >> "$GITHUB_OUTPUT"

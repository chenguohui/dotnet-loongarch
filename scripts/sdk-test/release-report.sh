#!/usr/bin/env bash
# ============================================================================
# release-report.sh —— 在 release.yml 中按 release_tag 汇总发布自检报告
#
# 汇总四类结果（全部来自本次 run，不重新下载 Release 资产）：
#   1. 构建静态自检：build job 产出的 selfcheck-<variant>.md
#   2. 发布后静态体检：在本地资产上运行 scripts/selfcheck-release.sh
#      （等价于 selfcheck.yml 里的逐资产检查，含 ildasm 的 analyzer 检查）
#   3. smoke 测试：test-smoke--<tag>--<variant> artifact 的 result.json/report.md
#   4. r2r 测试：test-r2r--<tag>--<variant> artifact 的 result.json/report.md
#
# 用法：
#   release-report.sh --tag TAG --assets-dir DIR --results-dir DIR \
#     --config config/targets.json [--ildasm FILE] --out report.md [--json result.json]
# ============================================================================
set -uo pipefail

TAG=""
ASSETS_DIR=""
RESULTS_DIR=""
CONFIG=""
ILDASM=""
OUT=""
JSON=""

while [ $# -gt 0 ]; do
  case "$1" in
    --tag)         TAG=${2:-};         shift 2 ;;
    --assets-dir)  ASSETS_DIR=${2:-};  shift 2 ;;
    --results-dir) RESULTS_DIR=${2:-}; shift 2 ;;
    --config)      CONFIG=${2:-};      shift 2 ;;
    --ildasm)      ILDASM=${2:-};      shift 2 ;;
    --out)         OUT=${2:-};         shift 2 ;;
    --json)        JSON=${2:-};        shift 2 ;;
    *) echo "release-report: 未知参数: $1" >&2; exit 2 ;;
  esac
done

for v in TAG ASSETS_DIR RESULTS_DIR CONFIG OUT; do
  [ -n "${!v}" ] || { echo "release-report: 缺参数: $v" >&2; exit 2; }
done
[ -f "$CONFIG" ] || { echo "release-report: 配置表不存在: $CONFIG" >&2; exit 2; }

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
SELFCHECK_RELEASE="$REPO_ROOT/scripts/selfcheck-release.sh"

export LC_ALL=C
WORK=$(mktemp -d /tmp/release-report.XXXXXX) || exit 2
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

# ---------------------------------------------------------------- 期望集 ----
mapfile -t VAR_ROWS < <(jq -r --arg tag "$TAG" '
  .variants as $V | .abis as $A
  | .targets | map(select(.enabled))
  | map(. + { sdk_version: (.sdk_version // (.ref | sub("^v"; "") | sub("-abi[12]\\.0$"; ""))) })
  | map(. + { release_tag: (.release_tag // ("v" + .sdk_version + "-" + .abi)) })
  | map(select(.release_tag == $tag))
  | .[]
  | [ .variant, .abi, ($V[.variant].rid // ""), ($A[.abi].elf_flags // ""),
      ($A[.abi].runtime_test // ""), ($V[.variant].glibc_max // ""),
      ($V[.variant].glibcxx_max // ""), .sdk_version ] | join("\u001f")
' "$CONFIG")
if [ "${#VAR_ROWS[@]}" -eq 0 ]; then
  echo "release-report: $TAG 在 $CONFIG 里没有 enabled 的 target" >&2
  exit 2
fi

# ------------------------------------------------------------- 逐变体收集 ----
declare -a ROW_JSONS=()
declare -a VAR_NAMES=()
declare -a OVERVIEW_ROWS=()
declare -a SUMMARY_JSON=()
OVERALL_OK=1

find_sdk_for_rid() {   # rid
  # assets 目录来自 upload-artifact：文件保留相对层级（build-info/、
  # dotnet/artifacts/assets/Release/... 等），必须递归找
  local rid=$1
  local -a hits=()
  mapfile -t hits < <(find "$ASSETS_DIR" -type f -name "dotnet-sdk-*-${rid}.tar.gz" | LC_ALL=C sort)
  [ "${#hits[@]}" -eq 1 ] && printf '%s' "${hits[0]}"
  return 0
}

find_selfcheck_md() {   # variant
  find "$ASSETS_DIR" -type f -name "selfcheck-$1.md" -print -quit 2>/dev/null || true
}

result_field() {   # json status
  local f=$1
  [ -f "$f" ] || { echo ""; return; }
  jq -r '.status // ""' "$f" 2>/dev/null || true
}

status_icon() {
  case "$1" in
    pass|ok) echo "✅" ;;
    fail|bad|error|missing) echo "❌" ;;
    skip) echo "➖" ;;
    *) echo "❓" ;;
  esac
}

for row in "${VAR_ROWS[@]}"; do
  IFS=$'\x1f' read -r variant abi rid eflags runtime_test glibc_max glibcxx_max sdk_version <<< "$row"
  VAR_NAMES+=("$variant")
  sdk=$(find_sdk_for_rid "$rid")

  row_json="$WORK/row-$variant.json"
  release_md="$WORK/selfcheck-release-$variant.md"
  rel_status="missing"

  if [ -n "$sdk" ]; then
    args=( --sdk "$sdk" --variant "$variant" --abi "$abi" --rid "$rid"
           --elf-flags "$eflags" --glibcxx-max "$glibcxx_max" --glibc-max "$glibc_max"
           --tag "$TAG" --out "$release_md" --json "$row_json" )
    [ -n "$ILDASM" ] && [ -x "$ILDASM" ] && args+=( --ildasm "$ILDASM" )
    bash "$SELFCHECK_RELEASE" "${args[@]}" >/dev/null 2>&1 || true
  fi
  if [ ! -f "$row_json" ]; then
    jq -nc --arg t "$TAG" --arg v "$variant" --arg a "${sdk:-}" \
      '{tag:$t, variant:$v, asset:($a | split("/") | last), status: (if $a == "" then "missing" else "error" end)}' > "$row_json"
  fi
  rel_status=$(jq -r '.status // "error"' "$row_json")
  ROW_JSONS+=("$row_json")

  # 构建静态自检（build job 的 selfcheck.sh 报告随 artifact 上传）
  build_md=$(find_selfcheck_md "$variant")
  if [ -z "$build_md" ] || [ ! -f "$build_md" ]; then
    build_st="missing"
  elif grep -q '未通过' "$build_md"; then
    build_st="bad"
  else
    build_st="ok"
  fi

  # 运行时测试结果（按配置 runtime_test 判定是否适用）
  smoke_json="$RESULTS_DIR/test-smoke--$TAG--$variant/result.json"
  r2r_json="$RESULTS_DIR/test-r2r--$TAG--$variant/result.json"
  smoke_st=""; r2r_st=""
  if [ "$runtime_test" = "full" ]; then
    smoke_st=$(result_field "$smoke_json"); [ -n "$smoke_st" ] || smoke_st="missing"
    r2r_st=$(result_field "$r2r_json");     [ -n "$r2r_st" ]     || r2r_st="missing"
  else
    smoke_st="na"; r2r_st="na"
  fi

  variant_ok=1
  [ -n "$sdk" ] || variant_ok=0
  [ "$build_st" = "ok" ] || variant_ok=0
  [ "$rel_status" = "ok" ] || variant_ok=0
  if [ "$runtime_test" = "full" ]; then
    [ "$smoke_st" = "pass" ] || variant_ok=0
    [ "$r2r_st" = "pass" ] || variant_ok=0
  fi
  [ "$variant_ok" -eq 1 ] || OVERALL_OK=0

  icon_static=$(status_icon "$build_st")
  icon_rel=$(status_icon "$rel_status")
  if [ "$smoke_st" = "na" ]; then
    smoke_cell="➖ 不适用"
    r2r_cell="➖ 不适用"
  else
    smoke_cell="$(status_icon "$smoke_st") $smoke_st"
    r2r_cell="$(status_icon "$r2r_st") $r2r_st"
  fi
  overall_cell=$([ "$variant_ok" -eq 1 ] && echo "✅ 通过" || echo "❌ 未通过")
  OVERVIEW_ROWS+=("| \`$variant\` | $abi | $icon_static $build_st | $icon_rel $rel_status | $smoke_cell | $r2r_cell | $overall_cell |")

  SUMMARY_JSON+=("$(jq -nc --arg variant "$variant" --arg abi "$abi" --arg rid "$rid" \
    --arg build_selfcheck "$build_st" --arg release_selfcheck "$rel_status" \
    --arg smoke "$smoke_st" --arg r2r "$r2r_st" --arg sdk "$(basename "${sdk:-}")" \
    --argjson variant_ok "$([ "$variant_ok" -eq 1 ] && echo true || echo false)" \
    '{variant:$variant, abi:$abi, rid:$rid, sdk_asset:$sdk,
      build_selfcheck:$build_selfcheck, release_selfcheck:$release_selfcheck,
      smoke:$smoke, r2r:$r2r, ok:$variant_ok}')")
done

# 缺失变体补行（与 selfcheck.yml 的总表口径一致）
for variant in "${VAR_NAMES[@]}"; do
  found=0
  for f in "${ROW_JSONS[@]}"; do
    [ "$(jq -r '.variant // ""' "$f")" = "$variant" ] && found=1
  done
  if [ "$found" -eq 0 ]; then
    jq -nc --arg t "$TAG" --arg v "$variant" \
      '{tag:$t, variant:$v, asset:"", status:"missing"}' > "$WORK/missing-$variant.json"
    ROW_JSONS+=("$WORK/missing-$variant.json")
    OVERALL_OK=0
  fi
done

# ----------------------------------------------------------- 生成总报告 ----
REPORT="$OUT"
mkdir -p "$(dirname "$OUT")"
{
  echo "# LoongArch .NET SDK 发布自检报告 · \`$TAG\`"
  echo
  echo "本报告由 \`release.yml\` 在本次构建 run 内生成：build 静态自检 + 发布后静态体检"
  echo "（等价于 \`selfcheck.yml\` 的逐资产检查）+ smoke / r2r 运行时测试。"
  echo
  echo "## 总览"
  echo
  echo "| 变体 | ABI | 构建静态自检 | 发布后静态体检 | smoke | r2r | 结论 |"
  echo "| --- | --- | --- | --- | --- | --- | --- |"
  printf '%s\n' "${OVERVIEW_ROWS[@]}"
  echo
  if printf '%s\n' "${VAR_ROWS[@]}" | grep -q $'\x1funsupported\x1f'; then
    echo "> ABI1.0（lns8）的 SDK CLI 在 QEMU 下无法启动（老世界信号 ABI，见 \`docs/abi-calibration.md\` 7.4.7），"
    echo "> 因此 smoke / r2r 不适用；只做静态自检与发布后静态体检。"
    echo
  fi

  echo "## 发布后静态体检总表"
  echo
  if [ "${#ROW_JSONS[@]}" -eq 0 ]; then
    echo "没有收到任何结果。"
  else
    jq -s -r '
      sort_by(.tag, .variant)
      | (["| 变体 | 资产 | 体积（压缩/解包） | e_flags | 解释器 | GLIBCXX | GLIBC | PE32+ / PE32 | 未 strip | CodeAnalysis | 结论 |",
          "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
        + [.[] | . as $r | ($r.status // "ok") as $s
           | ($s == "error" or $s == "missing") as $nd
           | [ $r.variant,
               (if ($r.asset // "") == "" then "<缺失>" else "`\($r.asset)`" end),
               (if $nd then "—" else "\($r.size_tar // "—") / \($r.size_unpacked // "—")" end),
               (if $nd then "—"
                elif ($r.elf_flags_ok == false) then "❌ \($r.elf_flags // "?")"
                else ($r.elf_flags // "—") end),
               (if $nd then "—"
                else ((($r.interp // "") | test("musl")) as $musl
                      | if ($r.interp_ok == false) then "❌ \(if $musl then "musl" else "glibc" end)"
                        else (if $musl then "musl" else "glibc" end) end)
                end),
               (if $nd then "—" elif ($r.glibcxx // "") == "" then "—（不检查）" elif ($r.glibcxx_ok == false) then "❌ \($r.glibcxx)" else $r.glibcxx end),
               (if $nd then "—" elif ($r.glibc // "") == "" then "—（不检查）" elif ($r.glibc_ok == false) then "❌ \($r.glibc)" else $r.glibc end),
               (if $nd then "—" else "\($r.pe_total // "—") / \($r.pe32 // "—")" end),
               (if $nd then "—"
                elif ($r.unstripped // 0) > 0 then "⚠️ \($r.unstripped)" else "0" end),
               (if $nd then "—"
                elif ($r.codeanalysis // "") == "" then "—（未查）"
                elif ($r.codeanalysis_ok == false) then "❌ \($r.codeanalysis)"
                else $r.codeanalysis end),
               (if $s == "missing" then "❌ 缺失"
                elif $s == "error" then "❌ 检查失败"
                elif ($r.bad // 0) > 0 then "❌ \($r.bad) 项问题"
                elif ($r.warn // 0) > 0 then "⚠️ \($r.warn) 条警告"
                else "✅ 通过" end)
             ] | "| " + join(" | ") + " |"])[]
    ' "${ROW_JSONS[@]}"
  fi
  echo
  echo "> ❌ = 检查出的问题；⚠️ = 需要人看一眼（未 strip 等）。"
  echo

  echo "## 运行时测试详情"
  echo
  for row in "${VAR_ROWS[@]}"; do
    IFS=$'\x1f' read -r variant abi rid eflags runtime_test glibc_max glibcxx_max sdk_version <<< "$row"
    if [ "$runtime_test" != "full" ]; then
      echo "### $variant / $abi（smoke / r2r 不适用）"
      echo
      continue
    fi
    for kind in smoke r2r; do
      if [ "$kind" = "smoke" ]; then
        md="$RESULTS_DIR/test-smoke--$TAG--$variant/report.md"
      else
        md="$RESULTS_DIR/test-r2r--$TAG--$variant/report.md"
      fi
      echo "### $variant / $abi · $kind"
      echo
      if [ -f "$md" ]; then
        echo "<details><summary>$kind 报告（$variant）</summary>"
        echo
        cat "$md"
        echo
        echo "</details>"
      else
        echo "没有收到 $kind 测试报告（测试 job 未运行、失败在产出报告之前，或构建缺失）。"
      fi
      echo
    done
  done

  echo "## 构建静态自检报告"
  echo
  for variant in "${VAR_NAMES[@]}"; do
    echo "<details><summary>build selfcheck · $variant</summary>"
    echo
    md=$(find_selfcheck_md "$variant")
    if [ -n "$md" ] && [ -f "$md" ]; then
      cat "$md"
    else
      echo "缺失（构建未产出 selfcheck-$variant.md）"
    fi
    echo
    echo "</details>"
    echo
  done

  echo "## 发布后静态体检明细"
  echo
  for variant in "${VAR_NAMES[@]}"; do
    echo "<details><summary>selfcheck-release · $variant</summary>"
    echo
    if [ -f "$WORK/selfcheck-release-$variant.md" ]; then
      cat "$WORK/selfcheck-release-$variant.md"
    else
      echo "缺失（资产不存在，检查未执行）"
    fi
    echo
    echo "</details>"
    echo
  done

  echo "## 结论"
  echo
  if [ "$OVERALL_OK" -eq 1 ]; then
    echo "**全绿** —— 所有变体的静态检查与适用变体的 smoke / r2r 均通过。"
  else
    echo "**未全绿** —— 见上表 ❌ 项。"
  fi
} > "$REPORT"

if [ -n "$JSON" ]; then
  mkdir -p "$(dirname "$JSON")"
  printf '%s\n' "${SUMMARY_JSON[@]}" | jq -s \
    --arg tag "$TAG" --argjson ok "$([ "$OVERALL_OK" -eq 1 ] && echo true || echo false)" \
    --arg report "$(basename "$REPORT")" \
    '{tag: $tag, ok: $ok, report: $report, variants: .}' > "$JSON"
fi

echo "报告已写入：$REPORT"
head -n 20 "$REPORT"

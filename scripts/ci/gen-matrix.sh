#!/usr/bin/env bash
# ============================================================================
# gen-matrix.sh —— 从 config/targets.json 生成 build / test / release 矩阵
#
# 用法：
#   gen-matrix.sh release --config CFG --group GROUP --fork FORK --out-dir DIR
#   gen-matrix.sh scheduled --config CFG --commit SHA --official-build-id ID --out-dir DIR
#
# 输出（DIR 下）：
#   build.json     build-sdk.yml 的矩阵（{"include":[...]}）
#   test.json      sdk-test.yml 的矩阵（{"include":[...]}）
#   releases.json  release.yml release/report job 的矩阵（仅 release 模式）
#
# 共享同一套推导：targets + variants + abis，sdk_version / release_tag 推导、
# release 模式的一致性校验、runtime_test == full 过滤、rootfs/glibc 字段等。
# ============================================================================
set -euo pipefail

MODE=""
CONFIG=""
OUT_DIR=""
GROUP=""
FORK=""
COMMIT=""
OFFICIAL_BUILD_ID=""

while [ $# -gt 0 ]; do
  case "$1" in
    release|scheduled) MODE=$1; shift ;;
    --config)           CONFIG=${2:-}; shift 2 ;;
    --out-dir)          OUT_DIR=${2:-}; shift 2 ;;
    --group)            GROUP=${2:-}; shift 2 ;;
    --fork)             FORK=${2:-}; shift 2 ;;
    --commit)           COMMIT=${2:-}; shift 2 ;;
    --official-build-id) OFFICIAL_BUILD_ID=${2:-}; shift 2 ;;
    *) echo "gen-matrix: 未知参数: $1" >&2; exit 2 ;;
  esac
done

[ -n "$MODE" ] && [ -n "$CONFIG" ] && [ -n "$OUT_DIR" ] || {
  echo "用法: gen-matrix.sh release|scheduled --config CFG --out-dir DIR ..." >&2; exit 2
}
[ -f "$CONFIG" ] || { echo "gen-matrix: 配置表不存在: $CONFIG" >&2; exit 2; }
mkdir -p "$OUT_DIR"

ENRICHED="$OUT_DIR/.enriched.json"

if [ "$MODE" = "release" ]; then
  [ -n "$GROUP" ] || { echo "gen-matrix: release 模式需要 --group" >&2; exit 2; }
  [ -n "$FORK" ] || { echo "gen-matrix: release 模式需要 --fork" >&2; exit 2; }

  # 与原来 release.yml prepare 相同的推导 + 一致性校验
  jq -c --arg g "$GROUP" '
    .variants as $V | .abis as $A
    | .targets
    | map(. + $V[.variant] + $A[.abi]
        + { sdk_version: (.sdk_version // (.ref | sub("^v"; "") | sub("-abi[12]\\.0$"; ""))) })
    | map(. + { release_tag: (.release_tag // ("v" + .sdk_version + "-" + .abi)) })
    | map(select(.enabled))
    | ([.[] | select((.docker_tag // "") == "" or (.elf_flags // "") == "" or (.rid // "") == "") | .target]) as $bad_join
    | (group_by(.ref) | [.[] | select((map(.group + "/" + .abi) | unique | length) > 1)
        | (.[0].ref + " → " + (map(.group + "/" + .abi) | unique | join(", ")))]) as $bad_ref
    | ([.[] | . as $t | select($t.release_tag | endswith("-" + $t.abi) | not) | $t.target]) as $bad_tag
    | if ($bad_join | length) > 0 then
        error("variant / abi 不在配置表中: " + ($bad_join | join(", ")))
      elif ($bad_ref | length) > 0 then
        error("同一 ref 对应多个 (group, abi): " + ($bad_ref | join("; ")))
      elif ($bad_tag | length) > 0 then
        error("release_tag 后缀与 abi 不一致: " + ($bad_tag | join(", ")))
      else . end
    | map(select($g == "all" or .group == $g))
  ' "$CONFIG" > "$ENRICHED"

  jq -c --arg fork "$FORK" '
    [ .[]
      | { artifact_name: ("assets--" + .release_tag + "--" + .variant),
          selfcheck_artifact_name: ("selfcheck--" + .release_tag + "--" + .variant),
          release_tag, variant, abi, sdk_version, major, runtime_test,
          os, rid, docker_tag, branding, buildid, elf_flags, glibc_max, glibcxx_max,
          ref, fork: $fork, commit: "",
          run_selfcheck: true, write_build_info: true,
          upload_runtimes: (.runtime_tarballs // false) } ]
    | {include: .}
  ' "$ENRICHED" > "$OUT_DIR/build.json"

  jq -c '
    [ .[]
      | select((.runtime_test // "") == "full" and (.test_rootfs // "") != "")
      | { test_id: (.release_tag + "--" + .variant),
          artifact_name: ("assets--" + .release_tag + "--" + .variant),
          release_tag, variant, abi, rid, elf_flags, sdk_version, major, runtime_test,
          test_rootfs, test_invariant: (.test_invariant // "1"),
          glibc_max: (.glibc_max // ""), glibcxx_max: (.glibcxx_max // "") } ]
    | {include: .}
  ' "$ENRICHED" > "$OUT_DIR/test.json"

  # 每个 release_tag 一个 Release；expect 为该 Release 应有的变体
  jq -c '
    group_by(.release_tag) | map({
      release_tag: .[0].release_tag,
      group:       .[0].group,
      abi:         .[0].abi,
      prerelease:  (.[0].release_tag | contains("-rc.") or contains("-preview.")),
      is_default:  (.[0].release_tag | contains("-abi1.0") | not),
      expect:      (map(.variant) | sort)
    })
    | ([.[] | select((.prerelease | not) and .is_default)] | length) as $n
    | {include: map(. + {latest: ($n == 1 and (.prerelease | not) and .is_default)})}
  ' "$ENRICHED" > "$OUT_DIR/releases.json"
else
  # scheduled：固定构建 abi2.0 的 lns23 + alpine 两个变体（来源仍是 config 的 variants 表）
  [ -n "$COMMIT" ] || { echo "gen-matrix: scheduled 模式需要 --commit" >&2; exit 2; }
  [ -n "$OFFICIAL_BUILD_ID" ] || { echo "gen-matrix: scheduled 模式需要 --official-build-id" >&2; exit 2; }

  jq -c --arg commit "$COMMIT" --arg buildid "$OFFICIAL_BUILD_ID" '
    .variants as $V | .abis as $A
    | ["lns23", "alpine"]
    | map(. as $vn | $V[$vn] as $v
        | { test_id: ("scheduled--" + $vn),
            artifact_name: ("assets--scheduled--" + $vn),
            variant: $vn, abi: "abi2.0",
            os: $v.os, rid: $v.rid, docker_tag: $v.docker_tag,
            major: 0, branding: "repodefault", buildid: $buildid,
            sdk_version: "", ref: "", fork: "", commit: $commit,
            run_selfcheck: false, write_build_info: false, upload_runtimes: false,
            elf_flags: $A["abi2.0"].elf_flags,
            test_rootfs: $v.test_rootfs,
            test_invariant: ($v.test_invariant // "1"),
            glibc_max: ($v.glibc_max // ""),
            glibcxx_max: ($v.glibcxx_max // ""),
            runtime_test: $A["abi2.0"].runtime_test })
  ' "$CONFIG" > "$ENRICHED"

  jq -c '
    [ .[]
      | { artifact_name, variant, abi, sdk_version, major, runtime_test,
          os, rid, docker_tag, branding, buildid, elf_flags, glibc_max, glibcxx_max,
          ref, fork, commit, run_selfcheck, write_build_info, upload_runtimes } ]
    | {include: .}
  ' "$ENRICHED" > "$OUT_DIR/build.json"

  jq -c '
    [ .[]
      | select((.runtime_test // "") == "full" and (.test_rootfs // "") != "")
      | { test_id, artifact_name, variant, abi, rid, elf_flags, sdk_version, major, runtime_test,
          test_rootfs, test_invariant, glibc_max, glibcxx_max } ]
    | {include: .}
  ' "$ENRICHED" > "$OUT_DIR/test.json"
fi

rm -f "$ENRICHED"
echo "gen-matrix($MODE): build=$(jq '.include | length' "$OUT_DIR/build.json") test=$(jq '.include | length' "$OUT_DIR/test.json")"

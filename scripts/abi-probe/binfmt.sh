#!/usr/bin/env bash
# ============================================================================
# binfmt.sh —— 手工管理宿主机的 loongarch64 binfmt handler（本地校准用）
#
# 为什么不用 tonistiigi/binfmt 一条命令搞定：那个工具装完只报「已注册」，
# 切换解释器要先卸再装（否则静默跳过），而且没法在同一台机器上快速对比两个
# 不同版本的 qemu。这里把解释器直接指向本地文件，方便逐版本对比。
#
# 两个关键点：
#   1. binfmt_misc 只匹配 ELF 头里的 e_machine，**不匹配 e_flags** —— 所以
#      ABI1.0(0x3) 与 ABI2.0(0x43) 共用同一个 handler，一个架构只能有一个。
#      想按 ABI 分别指定模拟器是做不到的，这也是 test.yml 必须每个 ABI 一个 job 的原因。
#   2. 注册里的 F 标志 = 内核在注册时就把解释器 fd 打开并缓存，之后解释器文件
#      被删/换掉都不影响已注册的 handler（所以 --rm 的容器里跑 qemu 也没问题）。
#      反过来说，**换了 emu 文件必须重新 register**，光改文件不会生效。
#
# 本机没有免密 sudo，所以走 privileged 容器；宿主机的 binfmt_misc 直接 bind 进去。
#
# 用法：
#   binfmt.sh fetch <名字> <binfmt 镜像>   从镜像里提取 qemu-loongarch64 到 emu/<名字>
#   binfmt.sh install <名字>               注册 handler 指向 emu/<名字>
#   binfmt.sh status                       查看当前 handler
#   binfmt.sh uninstall                    移除 handler
#   binfmt.sh restore-ubuntu               恢复成本机发行版自带的注册（收工必做！）
# ============================================================================
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
EMU_DIR=${EMU_DIR:-$HERE/emu}
REG_IMG=mcr.microsoft.com/azurelinux/base/core:3.0   # 只要能 bind mount 且有 bash 就行

MAGIC='\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x02\x01'
MASK='\xff\xff\xff\xff\xff\xff\xff\xfc\x00\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff'
# 本机（Ubuntu + qemu-user-binfmt）的原始注册，来自 /usr/lib/binfmt.d/qemu-loongarch64.conf
UBUNTU_LINE=':qemu-loongarch64:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x02\x01:\xff\xff\xff\xff\xff\xff\xff\xfc\x00\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/usr/libexec/qemu-binfmt/loongarch64-binfmt-P:OPF'

run_reg() {
  # 注意：解释器路径是在**注册进程的命名空间**里解析的（F 标志要求注册时就打开解释器 fd），
  # 所以恢复发行版注册时必须把解释器挂进容器，否则 write 报的是 ENOENT，很误导。
  # 而 /usr/libexec/qemu-binfmt/*-binfmt-P 是相对符号链接（-> ../../bin/qemu-*-static），
  # 光挂 /usr/libexec/qemu-binfmt 不够 —— 链接目标 /usr/bin/qemu-loongarch64-static
  # 也要挂进去，否则在容器里解析不到。
  docker run --rm --privileged \
    -v /proc/sys/fs/binfmt_misc:/binfmt \
    -v "$EMU_DIR":/emu \
    -v /usr/libexec/qemu-binfmt:/usr/libexec/qemu-binfmt:ro \
    -v /usr/bin/qemu-loongarch64-static:/usr/bin/qemu-loongarch64-static:ro \
    "$REG_IMG" bash -c "$1"
}

# 注册行格式：:名字:类型:magic:mask:解释器:标志
#   P = 保留 argv[0]（否则被模拟的程序看不到自己的名字）
#   O = 用打开的解释器 fd（配合 F）
#   C = 不按 coredump 处理（直接当普通 exec）
#   F = 注册时固定解释器 fd
install_line() {
  run_reg "
    [ -e /binfmt/qemu-loongarch64 ] && echo -1 > /binfmt/qemu-loongarch64
    echo '$1' > /binfmt/register
    echo '--- 注册结果 ---'; cat /binfmt/qemu-loongarch64 2>&1 || echo '(无)'
  "
}

case "${1:-status}" in
  fetch)
    name=${2:?用法: binfmt.sh fetch <名字> <binfmt 镜像>}
    image=${3:?用法: binfmt.sh fetch <名字> <binfmt 镜像>}
    mkdir -p "$EMU_DIR"
    id=$(docker create "$image") || exit 1
    # 两个 binfmt 镜像都把模拟器放在 /usr/bin/qemu-loongarch64
    docker cp "$id:/usr/bin/qemu-loongarch64" "$EMU_DIR/$name" || { docker rm -f "$id" >/dev/null; exit 1; }
    docker rm -f "$id" >/dev/null
    chmod +x "$EMU_DIR/$name"
    "$EMU_DIR/$name" --version | head -1
    ;;

  install)
    name=${2:?用法: binfmt.sh install <emu 名>}
    [ -x "$EMU_DIR/$name" ] || { echo "没有可执行的 $EMU_DIR/$name（先 fetch）" >&2; exit 1; }
    install_line ":qemu-loongarch64:M::${MAGIC}:${MASK}:/emu/${name}:POCF"
    ;;

  restore-ubuntu)
    install_line "$UBUNTU_LINE"
    ;;

  uninstall)
    run_reg "
      [ -e /binfmt/qemu-loongarch64 ] && echo -1 > /binfmt/qemu-loongarch64
      ls /binfmt/qemu-loongarch64 2>&1 || echo '(已移除)'
    "
    ;;

  status)
    cat /proc/sys/fs/binfmt_misc/qemu-loongarch64 2>&1 || echo '(当前没有 loongarch64 handler)'
    ;;

  *) echo "用法: binfmt.sh {fetch <名> <镜像>|install <名>|status|uninstall|restore-ubuntu}" >&2; exit 2 ;;
esac

#!/usr/bin/env bash
# 执行控制诊断：查清内置 Node 为什么报「权限不够」。
#
# ⚠️ 银河麒麟 KYSEC 环境下【不要】用 `bash diagnose-exec.sh`，那样只会回
#    `KYSEC: 权限不够`。用 stdin 入口（被 execve 的只有系统自带的 bash）：
#
#    cat diagnose-exec.sh | bash -s --                        # 自动探测
#    cat diagnose-exec.sh | bash -s -- /path/to/runtime/bin/node
#
# 本文件由打包脚本以 LF 行尾打进离线包，不需要手打、不会带 CRLF。
# 全程只读 + 用完即删的临时探针，普通用户即可，不需要 root / sudo。
# 不依赖 BASH_SOURCE，从 stdin 跑也安全（已用 :- 兜底）。
# ★ 若 7 项全失败（连 /tmp 里的 /bin/true 都跑不了）：先重启一次整机再复测。
#   实测麒麟 V10 上重启后同一份包即可正常执行，别急着改 KYSEC 策略。
set -uo pipefail

NODE="${1:-}"
if [ -z "$NODE" ]; then
  for c in \
    "$PWD/runtime/bin/node" \
    "$HOME/.local/share/deepseek-harness/runtime/bin/node" \
    "$HOME/dsh/"*-offline-*/runtime/bin/node; do
    if [ -f "$c" ]; then NODE="$c"; break; fi
  done
fi
if [ -z "$NODE" ] || [ ! -f "$NODE" ]; then
  printf '没找到 node。请显式传路径：\n  cat diagnose-exec.sh | bash -s -- /path/to/runtime/bin/node\n' >&2
  exit 1
fi
D="$(cd "$(dirname "$NODE")" && pwd)"
printf '目标：%s\n' "$NODE"

printf '\n── [1] 文件身份（不是 ELF 就说明文件被破坏）\n'
file "$NODE" 2>/dev/null || printf '  (file 命令不可用)\n'
stat -c '  mode=%A(%a) uid=%u gid=%g size=%s inode=%i' "$NODE" 2>/dev/null || true
printf '  头4字节(应为 7f 45 4c 46): '
head -c 4 "$NODE" | od -An -tx1

printf '\n── [2] 挂载属性（看 OPTIONS 里有没有 noexec）\n'
if command -v findmnt >/dev/null 2>&1; then
  findmnt -T "$D" -o TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null | head -3
else
  mount 2>/dev/null | grep -E ' /home| / ' | head -3
fi

printf '\n── [3] ELF 执行基线 + 同目录对照\n'
if /bin/true 2>/dev/null; then printf '  系统路径 ELF 能跑\n'; else printf '  连系统路径 ELF 都跑不了\n'; fi
if cp /bin/true "$D/.dsh-probe" 2>/dev/null && chmod 755 "$D/.dsh-probe" 2>/dev/null; then
  if "$D/.dsh-probe" 2>/dev/null; then
    printf '  拷进本目录能跑 → 问题在 node 这个文件本身\n'
  else
    printf '  拷进本目录不能跑 → 看 [2]；无 noexec 则是 KYSEC 按文件标签拦（新文件也不给标签）\n'
  fi
  rm -f "$D/.dsh-probe"
else
  printf '  无法在同目录建探针（只读或不允许写）\n'
  rm -f "$D/.dsh-probe" 2>/dev/null || true
fi

printf '\n── [4] 安全标签 / xattr / 执行控制状态\n'
if command -v getfattr >/dev/null 2>&1; then
  getfattr -d -m- "$NODE" 2>/dev/null | head -12 || printf '  (无 xattr 或读取被拒)\n'
else
  printf '  (getfattr 不可用)\n'
fi
ls -lZ "$NODE" 2>/dev/null || true
lsattr "$NODE" 2>/dev/null || true
if command -v getstatus >/dev/null 2>&1; then
  getstatus 2>/dev/null | head -12
else
  printf '  (getstatus 不可用)\n'
fi

printf '\n── [5] ld.so 直载（只测 mmap(PROT_EXEC)）\n'
LD_OK=0
for LD in /lib64/ld-linux-x86-64.so.2 /lib/ld-linux-aarch64.so.1 \
          /lib/x86_64-linux-gnu/ld-linux-x86-64.so.2 /lib/aarch64-linux-gnu/ld-linux-aarch64.so.1; do
  [ -x "$LD" ] || continue
  printf '  试 %s\n' "$LD"
  "$LD" "$NODE" --version 2>&1 | head -3
  LD_OK=1
  break
done
[ "$LD_OK" = "1" ] || printf '  没找到可用的动态加载器\n'

printf '\n── [6] 换 inode 后是否恢复（不改内容，只换 inode）\n'
NEW="$D/node.dsh-new"
if cat "$NODE" > "$NEW" 2>/dev/null && chmod 755 "$NEW" 2>/dev/null; then
  "$NEW" --version 2>&1 | head -2
  rm -f "$NEW"
else
  printf '  无法在同目录新建文件\n'
  rm -f "$NEW" 2>/dev/null || true
fi

printf '\n── [7] /tmp 对照（换分区）\n'
if cp /bin/true /tmp/.dsh-probe 2>/dev/null && chmod 755 /tmp/.dsh-probe 2>/dev/null; then
  if /tmp/.dsh-probe 2>/dev/null; then printf '  /tmp 能跑 ELF\n'; else printf '  /tmp 也不能跑\n'; fi
  rm -f /tmp/.dsh-probe
else
  printf '  /tmp 不可写\n'
fi

printf '\n判读要点：\n'
printf '  [1] 头4字节不是 7f 45 4c 46 → 文件损坏，重新拷 *.tar.gz 原件\n'
printf '  [3] 拷进目录不能跑 + [2] 有 noexec → 换到未挂 noexec 的分区解压\n'
printf '  [3] 拷进目录不能跑 + [2] 无 noexec → KYSEC 按文件标签拦，不是目录问题\n'
printf '  [5] failed to map segment   → mmap(PROT_EXEC) 被拒，属挂载/安全策略\n'
printf '  [6] 换 inode 后能出 v24.x   → 原 inode 带不可信标签，本机 tar -xzf 重新解压原件\n'
printf '  [4] security.kysec 存在     → 文件带 KYSEC 安全标签；exec control 即使是 warning\n'
printf '                               也可能被可信标签机制在 mmap(PROT_EXEC) 层拦下\n'
printf '  [7] /tmp 也不能跑 + [5] failed to map segment + [6] 换 inode 无效\n'
printf '                             → 全局安全策略；★先重启一次再复测★（实测这样就好）\n'
printf '  重启后仍不行 → 才找管理员加白名单 / 调 setstatus，别一上来改安全策略\n'
printf '  注意：切 root / sudo 再执行 node 同样无效，要改的是策略不是身份\n'
printf '  重启后记得清理临时探针、chmod 回 755，并跑 verify-install.sh 自检\n'

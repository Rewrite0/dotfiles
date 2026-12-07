#!/usr/bin/env bash
# 配置「挂起到内存 → 30 分钟无操作后落盘休眠（suspend-then-hibernate）」。
#
# 会修改：
#   /etc/fstab                                        swap 文件 +（btrfs）nodatacow 子卷挂载
#   /swap/swapfile 或 /swapfile                       swap 文件，大小 = RAM 向上取整到 GiB
#   /etc/default/limine | /etc/default/grub | /etc/kernel/cmdline
#                                                    resume=<根设备> resume_offset=<偏移>
#   /etc/mkinitcpio.conf                             仅 busybox initramfs 才补 resume hook
#   /etc/systemd/sleep.conf.d/10-hibernate.conf       HibernateDelaySec=30min
#   /etc/systemd/logind.conf.d/10-sleep-keys.conf     电源键（笔记本再加合盖）→ suspend-then-hibernate
#
# 限制：swap 只能放在 ext4 或 btrfs 上，其它文件系统直接退出。
# 回滚：见脚本末尾输出。
set -euo pipefail

SELF=$(readlink -f -- "${BASH_SOURCE[0]}")
SCRIPT_NAME=$(basename -- "$SELF")

log() { printf '\n=== %s ===\n' "$*"; }
warn() { printf '警告：%s\n' "$*" >&2; }
die() {
  printf '错误：%s\n' "$*" >&2
  exit 1
}
have() { command -v "$1" >/dev/null 2>&1; }

# 第一次真正修改某文件前备份一份，重复运行不会把备份覆盖成“已改过的版本”
backup_once() {
  local f=$1
  [[ -e $f ]] || return 0
  [[ -e $f.pre-hibernate ]] && return 0
  cp -a -- "$f" "$f.pre-hibernate"
  echo "已备份 $f → $f.pre-hibernate"
}

usage() {
  cat <<'EOF'
用法：configure-hibernate.sh [--check]

把「挂起到内存 → 30 分钟后落盘休眠」配好：
  1. 创建与 RAM 等大的 swap（ext4 用 /swapfile；btrfs 用 nodatacow 子卷 /swap）
  2. 内核参数 resume= / resume_offset=（自动识别 limine / grub / UKI）
  3. systemd HibernateDelaySec=30min
  4. logind 电源键 → suspend-then-hibernate；笔记本再加合盖 → suspend-then-hibernate

参数：
  --check   只检测并打印将要做什么，不做任何修改（不需要 root）
  --force   即使检测到已经配置过，也重新执行全部步骤

可覆盖的环境变量：
  SWAP_SIZE_MIB     swap 大小，MiB（默认 = RAM 向上取整到 GiB）
  SWAP_FILE         ext4 下的 swap 文件（默认 /swapfile）
  SWAP_MOUNT        btrfs 下 swap 子卷挂载点（默认 /swap）
  SWAP_PRI          swap 优先级，须低于 zram 的 100（默认 50）
  SWAP_RECREATE=1   已有 swap 文件大小不符时直接重建（默认报错退出）
  HIBERNATE_DELAY   systemd HibernateDelaySec（默认 30min）
EOF
}

MODE=apply
FORCE=0
case ${1-} in
  -h | --help)
    usage
    exit 0
    ;;
  --check) MODE=check ;;
  --force) FORCE=1 ;;
  '') ;;
  *)
    echo "未知参数：$1（--help 查看用法）" >&2
    exit 2
    ;;
esac

if [[ $MODE == apply && $EUID -ne 0 ]]; then
  echo "需要 root 才能改 fstab / 引导参数 / systemd 配置，使用 sudo 重新执行…"
  exec sudo -- "$SELF" "$@"
fi

# ---- 防并发：两个实例同时 dd 同一个文件会毁掉备份和 fstab
if [[ $MODE == apply ]]; then
  LOCK_FILE=${LOCK_FILE:-/run/configure-hibernate.lock}
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    die "另一个实例正在运行（锁 $LOCK_FILE），请等它结束"
  fi
  # 中断时明确告知残留状态，避免用户以为“什么都没发生”
  on_exit() {
    local rc=$?
    if ((rc != 0)); then
      printf '\n中断（退出码 %d）。已完成的步骤不会自动回滚，重跑本脚本会接着补齐；\n' "$rc" >&2
      printf '若在创建 swap 阶段被打断，残留的全零文件会被自动识别并重建。\n' >&2
    fi
    rm -f -- "$LOCK_FILE"
  }
  trap on_exit EXIT
  trap 'exit 130' INT TERM HUP
fi

HIBERNATE_DELAY=${HIBERNATE_DELAY:-30min}
SWAP_PRI=${SWAP_PRI:-50}
SWAP_RECREATE=${SWAP_RECREATE:-0}

# 本脚本真正创建过的东西才在回滚里提；复用的资源不算
CREATED_SWAP=0
CREATED_SUBVOL=0

FSTAB_BEGIN='# >>> system-setup/hibernate >>>'
FSTAB_END='# <<< system-setup/hibernate <<<'

LIMINE_CONF=/etc/default/limine
GRUB_CONF=/etc/default/grub
UKI_CMDLINE=/etc/kernel/cmdline
MKINITCPIO_CONF=/etc/mkinitcpio.conf
SLEEP_CONF=/etc/systemd/sleep.conf.d/10-hibernate.conf
LOGIND_CONF=/etc/systemd/logind.conf.d/10-sleep-keys.conf
STATE_FILE=/var/lib/system-setup/hibernate.state

# ---------------------------------------------------------------- 通用小工具

# 用新行替换匹配 awk 正则的那一行；没有匹配则追加。保留原文件权限。
replace_line() { # $1=file $2=awk-regex $3=new-line
  local file=$1 tmp mode
  tmp=$(mktemp)
  RE=$2 NEWLINE=$3 awk '
    !done && $0 ~ ENVIRON["RE"] { print ENVIRON["NEWLINE"]; done = 1; next }
    { print }
    END { if (!done) print ENVIRON["NEWLINE"] }
  ' "$file" >"$tmp"
  mode=$(stat -c %a -- "$file")
  install -m "$mode" -- "$tmp" "$file"
  rm -f -- "$tmp"
}

strip_resume() { # 从参数串里去掉旧的 resume 设置
  local out=() t
  for t in $1; do
    case $t in
      resume=* | resume_offset=* | noresume) continue ;;
    esac
    out+=("$t")
  done
  printf '%s' "${out[*]:-}"
}

merge_cmdline() { # 已有内核参数 + RESUME_PARAMS
  local base
  base=$(strip_resume "$1")
  if [[ -n $base ]]; then
    printf '%s %s' "$base" "$RESUME_PARAMS"
  else
    printf '%s' "$RESUME_PARAMS"
  fi
}

is_laptop() {
  local f
  for f in /sys/class/power_supply/*/type; do
    [[ -r $f ]] || continue
    [[ $(<"$f") == Battery ]] && return 0
  done
  case $(cat /sys/class/dmi/id/chassis_type 2>/dev/null || true) in
    8 | 9 | 10 | 14) return 0 ;; # portable / laptop / notebook / subnotebook
  esac
  return 1
}

# ------------------------------------------------------------------ 环境探测

detect() {
  # 内核是否支持休眠到磁盘
  local states
  states=$(</sys/power/state)
  [[ $states == *disk* ]] || die "/sys/power/state 里没有 disk（$states），内核不支持休眠"

  # 内核 lockdown 会直接禁止休眠
  if [[ -r /sys/kernel/security/lockdown ]]; then
    local ld
    ld=$(</sys/kernel/security/lockdown)
    [[ $ld == *'[none]'* ]] ||
      die "内核 lockdown 已启用（$ld），休眠被禁用；请从引导参数去掉 lockdown=…"
  fi

  # 根文件系统：只支持 ext4 / btrfs
  ROOT_FSTYPE=$(findmnt -no FSTYPE --target /)
  case $ROOT_FSTYPE in
    ext4 | btrfs) ;;
    *) die "根文件系统是 $ROOT_FSTYPE，本脚本只支持 ext4 和 btrfs" ;;
  esac

  ROOT_UUID=$(findmnt -no UUID --target /)
  # 顶层挂载（subvolid=5）要设备路径，SOURCE 形如 /dev/nvme0n1p2[/@]
  ROOT_DEV=$(findmnt -nro SOURCE --target /)
  ROOT_DEV=${ROOT_DEV%%[*}
  [[ -n $ROOT_UUID ]] || die "读不到根文件系统的 UUID"

  # swap 大小 = RAM，向上取整到 GiB
  local mem_kib
  mem_kib=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
  RAM_MIB=$(((mem_kib + 1023) / 1024))
  SWAP_MIB=${SWAP_SIZE_MIB:-$(((RAM_MIB + 1023) / 1024 * 1024))}

  if [[ $ROOT_FSTYPE == btrfs ]]; then
    SWAP_MOUNT=${SWAP_MOUNT:-/swap}
    SWAP_FILE=$SWAP_MOUNT/swapfile
  else
    SWAP_FILE=${SWAP_FILE:-/swapfile}
    SWAP_MOUNT=$(dirname -- "$SWAP_FILE")
  fi

  # 引导方式（按优先级：limine → grub → UKI）
  BOOTLOADER=none
  if [[ -f $LIMINE_CONF ]]; then
    BOOTLOADER=limine
  elif [[ -f $GRUB_CONF ]]; then
    BOOTLOADER=grub
  elif [[ -f $UKI_CMDLINE ]]; then
    BOOTLOADER=uki
  fi

  if is_laptop; then IS_LAPTOP=1; else IS_LAPTOP=0; fi

  # ---- 环境变量校验（在算出大小之后、任何系统修改之前）
  [[ $SWAP_MIB =~ ^[1-9][0-9]{0,7}$ ]] ||
    die "SWAP_SIZE_MIB 必须是合理范围内的正整数（得到：$SWAP_MIB）"
  [[ $SWAP_PRI =~ ^([0-9]|[1-9][0-9])$ ]] ||
    die "SWAP_PRI 必须在 0-99 之间（得到：$SWAP_PRI）"
  [[ $SWAP_RECREATE == 0 || $SWAP_RECREATE == 1 ]] ||
    die "SWAP_RECREATE 只能是 0 或 1（得到：$SWAP_RECREATE）"
  [[ $SWAP_FILE == /* && $SWAP_MOUNT == /* ]] ||
    die "swap 路径必须是绝对路径（SWAP_FILE=$SWAP_FILE SWAP_MOUNT=$SWAP_MOUNT）"
  local p
  for p in "$SWAP_FILE" "$SWAP_MOUNT"; do
    [[ $p != *[[:space:]\\]* ]] ||
      die "不支持在 fstab 中使用含空白或反斜杠的路径：$p"
  done
  [[ $HIBERNATE_DELAY != *$'\n'* ]] || die "HIBERNATE_DELAY 不能含换行"
  if have systemd-analyze; then
    systemd-analyze timespan "$HIBERNATE_DELAY" >/dev/null 2>&1 ||
      die "无效的 HIBERNATE_DELAY：$HIBERNATE_DELAY（例：30min、2h）"
  fi

  # 已存在且够大的非 zram、非自管 swap 就直接复用，不再新建
  REUSE_SWAP=
  local name type size
  while read -r name type size _; do
    [[ $name == Filename ]] && continue
    [[ $name == /dev/zram* ]] && continue
    [[ $name == "$SWAP_FILE" ]] && continue # 自己建的，走常规流程（幂等）
    if ((size >= SWAP_MIB * 1024)); then       # /proc/swaps 的 Size 单位是 KiB
      REUSE_SWAP=$name
      break
    fi
  done </proc/swaps

  # 自动复用必须是“重启后依然会启用”的 swap，否则 resume 指向一个不存在的 swap
  if [[ -n $REUSE_SWAP ]]; then
    local reuse_opts
    if ! reuse_opts=$(findmnt --fstab --evaluate -nro OPTIONS \
      --types swap --source "$REUSE_SWAP" 2>/dev/null) || [[ -z $reuse_opts ]]; then
      die "$REUSE_SWAP 当前已启用但 /etc/fstab 里没有持久化条目（临时 swapon？）；请先把它写进 fstab 或手动指定 SWAP_FILE"
    fi
    [[ ! $reuse_opts =~ (^|,)noauto(,|$) ]] ||
      die "$REUSE_SWAP 在 fstab 里是 noauto，重启后不会启用，不能作为休眠目标"
  fi
}

# ------------------------------------------------------------------ fstab 写入

fstab_current_block() {
  B=$FSTAB_BEGIN E=$FSTAB_END awk '
    $0 == ENVIRON["B"] { inblock = 1 }
    inblock { print }
    $0 == ENVIRON["E"] { inblock = 0 }
  ' /etc/fstab
}

# 受管标记必须成对且唯一，否则拒绝改动（半截标记会让我一删到底，连带删掉 /boot /home）
fstab_check_markers() {
  B=$FSTAB_BEGIN E=$FSTAB_END awk '
    $0 == ENVIRON["B"] { if (inside || ++begins > 1) bad = 1; inside = 1 }
    $0 == ENVIRON["E"] { if (!inside || ++ends > 1) bad = 1; inside = 0 }
    END { exit (bad || inside || begins != ends) }
  ' /etc/fstab ||
    die "/etc/fstab 里的受管标记（$FSTAB_BEGIN … $FSTAB_END）不完整或重复，已停止修改，请先手动修正"
}

# 让受管块内容与期望一致；同时清掉块外与本脚本重复的旧条目。
# 不提前 return：块外残留条目也需要清理。
fstab_ensure() { # $@=块内的行
  local desired tmp line
  fstab_check_markers

  desired=$(printf '%s\n' "$FSTAB_BEGIN" "$@" "$FSTAB_END")

  tmp=$(mktemp)
  B=$FSTAB_BEGIN E=$FSTAB_END F=$SWAP_FILE M=$SWAP_MOUNT awk '
    $0 == ENVIRON["B"] { skip = 1; next }
    $0 == ENVIRON["E"] { skip = 0; next }
    skip { next }
    # 块外残留：同一个 swap 文件、同一个 swap 挂载点
    $1 == ENVIRON["F"] && $3 == "swap" { next }
    $2 == ENVIRON["M"] && $3 == "btrfs" { next }
    { print }
  ' /etc/fstab >"$tmp"
  printf '%s\n' "$desired" >>"$tmp"

  # 比较整个结果，而不是只比受管块：这样块外残留也能被发现并清掉
  if cmp -s -- "$tmp" /etc/fstab; then
    rm -f -- "$tmp"
    echo "fstab 已是最新，跳过"
    return 0
  fi

  cp -p -- /etc/fstab "/etc/fstab.bak-$(date +%Y%m%d%H%M%S)-$$"
  install -m "$(stat -c %a -- /etc/fstab)" -- "$tmp" /etc/fstab
  rm -f -- "$tmp"

  for line in "$@"; do echo "fstab += $line"; done
}

# ------------------------------------------------------------------ swap 存储

# btrfs 上 swap 文件必须落在独立子卷里，且不能 COW/压缩（root 子卷有 compress=zstd）
#
# 关键：必须建在文件系统的**顶层**（subvolid=5）并命名 @swap。
# 直接 `btrfs subvolume create /swap` 是相对“当前挂载的根”解析的，而根是
# subvol=/@，于是会建成 @ 的嵌套子卷 /@/swap —— 命名不合本机 @ / @home / @log
# 的约定，更重要的是根子卷被 snapper 回滚时它会跟着受牵连。
btrfs_toplevel_mount() { # 输出一个挂在 subvolid=5 的临时目录
  local dir
  dir=$(mktemp -d)
  mount -o subvolid=5 -- "$ROOT_DEV" "$dir" ||
    die "挂载 $ROOT_DEV 的顶层（subvolid=5）失败"
  printf '%s' "$dir"
}

btrfs_ensure_swap_subvol() {
  local mp=$1 id top dirname name

  if mountpoint -q -- "$mp"; then
    [[ $(findmnt -nro FSTYPE --target "$mp") == btrfs ]] ||
      die "$mp 已挂载，但不是 btrfs"
    # subvolid 只在所属文件系统内有意义，写错文件系统会让 fstab 挂不上
    [[ $(findmnt -nro UUID --target "$mp") == "$ROOT_UUID" ]] ||
      die "$mp 不在根 btrfs 文件系统上，拒绝把它的 subvolid 写到根 UUID 下"
    SUBVOL_PATH=$(findmnt -nro OPTIONS --target "$mp" | grep -o 'subvol=[^,]*' | cut -d= -f2 || true)
    # 已经在错误位置（@ 的嵌套子卷）就别默默复用，明确要求回退重跑
    case ${SUBVOL_PATH-} in
      /@/*)
        die "$mp 挂在 $SUBVOL_PATH —— 这是 @ 的嵌套子卷（旧版本脚本的 bug），不是顶层 @swap。
    请先运行回退脚本清掉它，再重跑本脚本"
        ;;
    esac
    SUBVOLID=$(btrfs subvolume show "$mp" | awk '/Subvolume ID:/ {print $3}')
    [[ -n $SUBVOLID ]] || die "拿不到 $mp 的 subvolid"
    echo "$mp 已是 btrfs 子卷（$SUBVOL_PATH，subvolid=$SUBVOLID），复用"
    return 0
  fi

  if [[ -d $mp ]]; then
    # 目录里可能只是“上次没挂上”的残留：先试着按 fstab 重新挂载
    if mount -- "$mp" 2>/dev/null && mountpoint -q -- "$mp"; then
      SUBVOLID=$(btrfs subvolume show "$mp" | awk '/Subvolume ID:/ {print $3}')
      echo "$mp 已重新挂载（subvolid=$SUBVOLID）"
      return 0
    fi
    rmdir -- "$mp" 2>/dev/null ||
      die "$mp 已存在、非空且未挂载，无法创建子卷；请先清空或改用 SWAP_MOUNT=…"
  elif [[ -e $mp ]]; then
    die "$mp 已存在且不是目录"
  fi

  # 子卷名取挂载点的 basename，按本机约定加 @ 前缀（/swap → @swap）
  # 子卷固定建在顶层、名字带 @ 前缀；挂载点可以在任意路径
  name=@$(basename -- "$mp")

  log "在顶层（subvolid=5）创建子卷 $name"
  top=$(btrfs_toplevel_mount)

  if btrfs subvolume show "$top/$name" >/dev/null 2>&1; then
    echo "  顶层已存在 $name，直接复用"
    id=$(btrfs subvolume show "$top/$name" | awk '/Subvolume ID:/ {print $3}')
  else
    btrfs subvolume create "$top/$name" || {
      umount -- "$top" 2>/dev/null
      rmdir -- "$top" 2>/dev/null
      die "创建 $name 失败"
    }
    CREATED_SUBVOL=1
    id=$(btrfs subvolume show "$top/$name" | awk '/Subvolume ID:/ {print $3}')
  fi

  # 显式清理，不用 trap RETURN（在命令替换和嵌套函数里触发时机不可靠）
  umount -- "$top" 2>/dev/null || true
  rmdir -- "$top" 2>/dev/null || true

  [[ -n $id ]] || die "拿不到 $name 的 subvolid"
  SUBVOLID=$id
  SUBVOL_PATH=/$name
  echo "  已创建 $SUBVOL_PATH（subvolid=$SUBVOLID）"
}

# swap 文件在设备上的物理偏移（resume_offset 需要的值，单位：系统页）
swapfile_offset() {
  local path=$1 fstype page_size
  fstype=$(findmnt -nro FSTYPE --target "$path")
  case $fstype in
    btrfs)
      have btrfs || die "缺少 btrfs-progs"
      btrfs inspect-internal map-swapfile -r "$path" 2>/dev/null | tr -d '[:space:]'
      ;;
    ext4)
      # resume_offset 的单位是系统页，不是文件系统块（ext4 块可能是 1K 而页是 4K）
      have filefrag || die "缺少 filefrag（e2fsprogs）"
      page_size=$(getconf PAGESIZE)
      # 不能提前 exit：filefrag 会收到 SIGPIPE，pipefail 下整个管道变成 141
      filefrag -v -b"$page_size" "$path" | awk '
        $1 == "0:" && !found { v = $4; sub(/\.\.$/, "", v); found = 1 }
        END {
          if (!found || v !~ /^[0-9]+$/) exit 1
          print v
        }
      '
      ;;
    *) die "swap 文件落在 $fstype 上，不支持休眠" ;;
  esac
}

swap_active() {
  awk -v f="$1" 'NR > 1 && $1 == f { found = 1 } END { exit !found }' /proc/swaps
}

# 文件里到底是一个有效的 swap，还是上次中断留下的全零/半成品
is_swap_file() {
  have blkid || die "缺少 blkid（util-linux）"
  [[ $(blkid -p -s TYPE -o value -- "$1" 2>/dev/null) == swap ]]
}

create_swap() {
  local path=$1 exists_mib

  if [[ -L $path ]]; then
    die "$path 是符号链接，拒绝作为 swap 文件"
  fi

  if [[ -f $path ]]; then
    exists_mib=$(($(stat -c %s -- "$path") / 1048576))

    # 大小够不够只是必要条件：上次 dd 完、mkswap 前被打断会留下全零文件，
    # 直接当有效 swap 复用会在 swapon 时才报错（或静默启用一个未登记的东西）
    if ((exists_mib >= SWAP_MIB)) && is_swap_file "$path"; then
      chmod 600 -- "$path"
      echo "复用已有 swap 文件 $path（${exists_mib} MiB）"
      return 0
    fi

    if [[ $SWAP_RECREATE != 1 ]]; then
      if is_swap_file "$path"; then
        die "$path 只有 ${exists_mib} MiB，小于所需的 ${SWAP_MIB} MiB；加 SWAP_RECREATE=1 重建，或删除后重跑"
      fi
      die "$path 存在但不是有效 swap（上次中断留下的半成品？）；确认该文件无用后删除，或加 SWAP_RECREATE=1 重建"
    fi

    echo "重建 $path（${exists_mib} MiB → ${SWAP_MIB} MiB）"
    swap_active "$path" && swapoff -- "$path"
    rm -f -- "$path"
  fi

  log "创建 ${SWAP_MIB} MiB 的 $path"
  # 原子地、以 600 创建空文件，拒绝覆盖已存在的普通文件
  (
    umask 077
    set -o noclobber
    : >"$path"
  )
  # btrfs 上必须在文件还没有数据块时关 COW，否则 swapon 会以 "must not be COW" 拒绝。
  # 这一步失败就意味着整个脚本继续不下去，不能吞掉。
  if [[ $ROOT_FSTYPE == btrfs ]]; then
    chattr +C -- "$path" || die "在 $path 上设置 +C（NOCOW）失败，btrfs 无法把它当 swap"
  fi

  dd if=/dev/zero of="$path" bs=1M count="$SWAP_MIB" status=progress conv=fsync ||
    die "dd 写入 $path 失败（空间不足？）；残留的半成品会在下次运行中被识别并重建"
  CREATED_SWAP=1
  chmod 600 -- "$path"
  sync
  mkswap -- "$path" || die "mkswap $path 失败"
}

# --------------------------------------------------------------- 内核参数写入

# 把 "键=双引号字面量" 解析成纯值；不支持的写法直接拒绝。
# 用两次 ${line#...} 裁剪的话，行尾注释会被当成值的一部分，新参数会落进注释里。
parse_cmdline_assignment() { # $1=file $2=awk 正则 $3=人类可读的键名
  local file=$1 re=$2 key=$3 line count
  # 键名用白名单字符（含 [] 用于 KERNEL_CMDLINE[default]），操作符显式写成 (\+=|=)：
  # 用 [^=] 贪婪匹配会吞掉 += 的 +，把 += 静默改成 =，改变配置语义（+= 是追加）。
  # 注意 [] 必须放在字符类开头，写成 \[\] 会被当成转义后的 ] 而破坏整个正则。
  local value_re='^[[:space:]]*[A-Za-z0-9_][][A-Za-z0-9_-]*(\+=|=)"([^"\\$`]*)"([[:space:]]*(#.*)?)$'

  # 用 $re 而不是 $value_re：后者要求“双引号+行尾注释”的完整结构，grep -c 会数不准
  count=$(grep -cE "$re" "$file" || true)
  ((count == 1)) ||
    die "$file 里 $key 应该恰好有一行赋值，实际 $count 行；请先手动规范化再重跑"

  line=$(grep -m1 -E "$re" "$file")
  [[ $line =~ $value_re ]] ||
    die "$file 里 $key 不是受支持的双引号字面量（单引号/变量展开/多行都不支持），请先手动规范化"

  ASSIGN_OP=${BASH_REMATCH[1]}
  ASSIGN_BODY=${BASH_REMATCH[2]}
}

apply_cmdline() {
  local file new old

  case $BOOTLOADER in
    limine)
      file=$LIMINE_CONF
      backup_once "$file"

      old=$(grep -m1 -E '^[[:space:]]*KERNEL_CMDLINE\[default\]\+?=' "$file" || true)
      if [[ -n $old ]]; then
        parse_cmdline_assignment "$file" '^[[:space:]]*KERNEL_CMDLINE\[default\]\+?=' 'KERNEL_CMDLINE[default]'
        # 保留原操作符（= 还是 +=），不擅自改语义
        new="KERNEL_CMDLINE[default]${ASSIGN_OP}\"$(merge_cmdline "$ASSIGN_BODY")\""
        if [[ $new == "$old" ]]; then
          echo "$file 已含所需参数，未改动"
          CMDLINE_CHANGED=0
          return 0
        fi
        replace_line "$file" '^[[:space:]]*KERNEL_CMDLINE\[default\]\+?=' "$new"
      else
        new="KERNEL_CMDLINE[default]+=\"$RESUME_PARAMS\""
        printf '# 由 %s 添加\n%s\n' "$SCRIPT_NAME" "$new" >>"$file"
      fi
      CMDLINE_CHANGED=1
      echo "$file: $new"
      # 引导条目重建是有副作用的一步（重写 ESP、和 limine-snapper-sync 交互），
      # 参数没变就不重建
      have limine-update || die "找不到 limine-update，请手动重新生成引导条目"
      log "重建 Limine 条目 / UKI"
      limine-update
      ;;
    grub)
      file=$GRUB_CONF
      backup_once "$file"
      parse_cmdline_assignment "$file" '^[[:space:]]*GRUB_CMDLINE_LINUX_DEFAULT=' 'GRUB_CMDLINE_LINUX_DEFAULT'

      # GRUB_CMDLINE_LINUX 和 DEFAULT 会一起进入命令行，不能只清 DEFAULT 就宣称唯一
      if grep -qE '^[[:space:]]*GRUB_CMDLINE_LINUX=.*(resume=|resume_offset=|noresume)' "$file"; then
        die "$file 的 GRUB_CMDLINE_LINUX 里也有 resume 设置，请先手动统一到一处"
      fi

      new="GRUB_CMDLINE_LINUX_DEFAULT=\"$(merge_cmdline "$ASSIGN_BODY")\""
      old=$(grep -m1 -E '^[[:space:]]*GRUB_CMDLINE_LINUX_DEFAULT=' "$file")
      if [[ $new == "$old" ]]; then
        echo "$file 已含所需参数，未改动"
        CMDLINE_CHANGED=0
        return 0
      fi
      replace_line "$file" '^[[:space:]]*GRUB_CMDLINE_LINUX_DEFAULT=' "$new"
      CMDLINE_CHANGED=1
      echo "$file: $new"
      have grub-mkconfig || die "找不到 grub-mkconfig"
      log "重建 initramfs 与 grub.cfg"
      [[ -f $MKINITCPIO_CONF ]] && /usr/bin/mkinitcpio -P
      grub-mkconfig -o /boot/grub/grub.cfg
      ;;
    uki)
      file=$UKI_CMDLINE
      backup_once "$file"

      # 有 /etc/kernel/cmdline 并不能证明 “mkinitcpio -P 会重建真正被引导的 UKI”：
      # preset 可能不含 _uki、可能用 --cmdline 覆盖、也可能走 kernel-install。
      # 所以要求显式指定产物并事后验证，而不是报假成功。
      if [[ -z ${UKI_OUTPUT-} ]]; then
        die "检测到 UKI 引导（$UKI_CMDLINE），但无法确认当前实际引导的 .efi。请用 UKI_OUTPUT=/boot/EFI/Linux/xxx.efi 指定后重跑"
      fi
      [[ -f $UKI_OUTPUT ]] || die "UKI_OUTPUT=$UKI_OUTPUT 不存在"

      new=$(merge_cmdline "$(<"$file")")
      old=$(<"$file")
      if [[ $new == "$old" ]]; then
        echo "$file 已含所需参数，未改动"
        CMDLINE_CHANGED=0
      else
        printf '%s\n' "$new" >"$file"
        CMDLINE_CHANGED=1
        echo "$file: $new"
        log "重建 UKI"
        /usr/bin/mkinitcpio -P
      fi

      have readelf || die "缺少 readelf（binutils），无法验证 UKI 里的 .cmdline"
      readelf -p .cmdline -- "$UKI_OUTPUT" 2>/dev/null | grep -qF -- "$RESUME_PARAMS" ||
        die "$UKI_OUTPUT 的 .cmdline 里没有 $RESUME_PARAMS，重建没有生效"
      echo "✓ $UKI_OUTPUT 已包含 resume 参数"
      ;;
    *)
      warn "无法识别引导方式，请手动把以下参数加到内核命令行：$RESUME_PARAMS"
      ;;
  esac
}

# ------------------------------------------------------------- initramfs resume

# 只负责保证 HOOKS 正确，不在这里重建 initramfs：
#   - 避免和引导更新（limine-update / mkinitcpio -P）重复构建
#   - 避免“改完文本但重建失败”后，下次运行看到文本已含 resume 就跳过，留下缺 hook 的旧 initramfs
ensure_initramfs_resume() {
  if [[ ! -f $MKINITCPIO_CONF ]]; then
    warn "没有 $MKINITCPIO_CONF（可能用 dracut），请自行确认 initramfs 支持 resume="
    return 0
  fi
  local hooks updated
  hooks=$(grep -m1 -E '^HOOKS=' "$MKINITCPIO_CONF" || true)
  [[ -n $hooks ]] || {
    warn "$MKINITCPIO_CONF 里没有 HOOKS="
    return 0
  }
  if [[ $hooks == *systemd* || $hooks == *resume* ]]; then
    echo "initramfs 已具备 resume 能力：$hooks"
    return 0
  fi
  updated=${hooks/filesystems/resume filesystems}
  [[ $updated != "$hooks" ]] ||
    die "无法在 HOOKS 里插入 resume hook，请手动处理：$hooks"
  backup_once "$MKINITCPIO_CONF"
  replace_line "$MKINITCPIO_CONF" '^HOOKS=' "$updated"
  echo "$MKINITCPIO_CONF: $updated"
  NEED_INITRAMFS_REBUILD=1
}

# --------------------------------------------------- systemd 睡眠策略 / 电源键

write_sleep_conf() {
  install -d -m 755 -- "$(dirname -- "$SLEEP_CONF")"
  backup_once "$SLEEP_CONF"
  cat >"$SLEEP_CONF" <<EOF
# 由 system-setup/configure-hibernate.sh 生成，勿手改
# 挂起 $HIBERNATE_DELAY 后由 RTC 唤醒并落盘；无电池的机器只看这个时间
[Sleep]
HibernateDelaySec=$HIBERNATE_DELAY
EOF
  # cat > 新建时的权限跟 umask 走，显式拉正
  chmod 644 -- "$SLEEP_CONF"
  echo "$SLEEP_CONF: HibernateDelaySec=$HIBERNATE_DELAY"
}

write_logind_conf() {
  install -d -m 755 -- "$(dirname -- "$LOGIND_CONF")"
  backup_once "$LOGIND_CONF"
  {
    printf '# 由 system-setup/configure-hibernate.sh 生成，勿手改\n[Login]\n'
    printf 'HandlePowerKey=suspend-then-hibernate\n'
    printf 'HandlePowerKeyLongPress=poweroff\n'
    printf 'HandleSuspendKey=suspend-then-hibernate\n'
    if ((IS_LAPTOP)); then
      printf '# 笔记本：合盖也走「先挂起再休眠」，接电源时同样处理\n'
      printf 'HandleLidSwitch=suspend-then-hibernate\n'
      printf 'HandleLidSwitchExternalPower=suspend-then-hibernate\n'
      printf 'HandleLidSwitchDocked=ignore\n'
    fi
  } >"$LOGIND_CONF"
  chmod 644 -- "$LOGIND_CONF"
  if ((IS_LAPTOP)); then
    echo "$LOGIND_CONF: 电源键 / 合盖 → suspend-then-hibernate"
  else
    echo "$LOGIND_CONF: 电源键 → suspend-then-hibernate"
  fi
}

warn_on_manual_overrides() {
  local key
  for key in HandlePowerKey HandleLidSwitch HandleLidSwitchExternalPower; do
    if grep -qE "^${key}=" /etc/systemd/logind.conf 2>/dev/null; then
      warn "/etc/systemd/logind.conf 里显式设置了 $key，本脚本的 drop-in 会覆盖它"
    fi
  done
  # drop-in 按文件名顺序合并，后面的会盖掉前面的；自己写的文件正确 ≠ 最终生效值正确
  local later
  later=$(find "$(dirname -- "$LOGIND_CONF")" -maxdepth 1 -name '*.conf' ! -name "$(basename -- "$LOGIND_CONF")" | sort | tail -n +1 || true)
  if [[ -n $later ]]; then
    warn "以下 drop-in 也会影响 logind/sleep 取值，按文件名顺序可能覆盖本脚本："
    printf '  %s\n' $later >&2
  fi
}

# --------------------------------------------------------------- 已配置检测
#
# 防“执行过一次之后又执行一次”：重复执行本身大多幂等，但引导条目重建
# （limine-update / grub-mkconfig / mkinitcpio -P）有实际副作用，会重写 ESP、
# 与 limine-snapper-sync 之类的工具交互。所以已配置且状态一致时默认直接退出。

state_read() { # $1=键名
  [[ -f $STATE_FILE ]] || return 1
  awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2); found = 1 } END { exit !found }' "$STATE_FILE"
}

state_write() {
  install -d -m 755 -- "$(dirname -- "$STATE_FILE")"
  cat >"$STATE_FILE" <<EOF
# 由 ${SCRIPT_NAME} 写入，用于判断“已经配置过”，勿手改
version=1
swap_file=$SWAP_FILE
swap_mib=$SWAP_MIB
swap_subvol=${SUBVOL_PATH-}
resume=$RESUME_PARAMS
hibernate_delay=$HIBERNATE_DELAY
target_swap=$TARGET_SWAP
bootloader=$BOOTLOADER
EOF
  chmod 644 -- "$STATE_FILE"
}

# 已配置过 → 打印现状并跳过。返回 0 表示“无需做事，可以退出”。
#
# 这里刻意不重算 resume_offset：首次执行时 swap 文件还不存在，算不出来。
# 改成核对「记录下来的参数是否仍在引导配置里」，任何一个条件不满足就重新执行。
already_configured() {
  local prev_swap prev_mib prev_subvol prev_resume prev_delay prev_target prev_bl cmdfile

  prev_swap=$(state_read swap_file) || return 1   # 没有状态文件 = 首次执行
  prev_mib=$(state_read swap_mib)
  prev_subvol=$(state_read swap_subvol || true)
  # 现场取当前挂载的子卷路径：重跑时 btrfs 分支可能还没执行，SUBVOL_PATH 是空的
  local cur_subvol=""
  if mountpoint -q -- "$SWAP_MOUNT"; then
    cur_subvol=$(findmnt -nro OPTIONS --target "$SWAP_MOUNT" | grep -o 'subvol=[^,]*' | cut -d= -f2 || true)
  fi
  prev_resume=$(state_read resume)
  prev_delay=$(state_read hibernate_delay)
  prev_target=$(state_read target_swap)
  prev_bl=$(state_read bootloader)

  # 任何一项对不上（换了 swap 路径、内存变了、延迟改了、换了引导方式）都重新执行
  [[ $prev_swap == "$SWAP_FILE" ]] || return 1
  [[ $prev_mib == "$SWAP_MIB" ]] || return 1
  # 子卷位置也参与比对：旧版本脚本留下的 /@/swap 会被判为“不一致”，触发重新配置
  [[ $prev_subvol == "$cur_subvol" ]] || return 1
  [[ $prev_delay == "$HIBERNATE_DELAY" ]] || return 1
  [[ $prev_bl == "$BOOTLOADER" ]] || return 1
  [[ $prev_target == "$TARGET_SWAP" ]] || return 1
  [[ -n $prev_resume ]] || return 1

  # 现场复核，避免“状态文件在、东西却被删了”
  swap_active "$TARGET_SWAP" || return 1
  grep -qx "HibernateDelaySec=$HIBERNATE_DELAY" "$SLEEP_CONF" 2>/dev/null || return 1
  grep -qx 'HandlePowerKey=suspend-then-hibernate' "$LOGIND_CONF" 2>/dev/null || return 1

  case $BOOTLOADER in
    limine) cmdfile=$LIMINE_CONF ;;
    grub) cmdfile=$GRUB_CONF ;;
    uki) cmdfile=$UKI_CMDLINE ;;
    *) cmdfile= ;;
  esac
  [[ -n $cmdfile ]] && grep -qF -- "$prev_resume" "$cmdfile" || return 1

  cat <<EOF

=== 已经配置过，本次不做任何修改 ===

  swap        $TARGET_SWAP（$SWAP_MIB MiB，已启用）$([[ -n ${prev_subvol-} ]] && echo "，子卷 $prev_subvol")
  resume      $prev_resume
  休眠延迟    $prev_delay
  引导方式    $prev_bl

为什么跳过：重复执行会重新生成引导条目（重写 ESP，与 limine-snapper-sync /
grub-mkconfig / mkinitcpio 交互），没必要且有风险。

想改参数（如 HIBERNATE_DELAY=1h、SWAP_SIZE_MIB=16384），直接带环境变量跑：
  sudo env HIBERNATE_DELAY=1h $SELF
参数变了会自动重跑；想无条件重跑全部步骤：
  sudo $SELF --force

当前状态：
  cat $STATE_FILE
EOF
  return 0
}

# ------------------------------------------------------------------------ 主流程

detect

log "环境"
{
  echo "根文件系统   $ROOT_FSTYPE（UUID=$ROOT_UUID）"
  echo "内存         ${RAM_MIB} MiB"
  echo "swap 目标    ${SWAP_MIB} MiB @ ${REUSE_SWAP:-$SWAP_FILE}"
  [[ $ROOT_FSTYPE == btrfs ]] && echo "btrfs 子卷   $SWAP_MOUNT（nodatacow）"
  echo "引导方式     $BOOTLOADER"
  [[ $IS_LAPTOP == 1 ]] && echo "机型         笔记本（配了合盖触发点）" || echo "机型         台式 / 无电池"
  echo "休眠延迟     $HIBERNATE_DELAY"
}

if [[ $MODE == check ]]; then
  cat <<EOF

=== --check：未做任何修改，将执行 ===
  1. $([[ -n $REUSE_SWAP ]] && echo "复用已有 swap $REUSE_SWAP" || echo "创建 ${SWAP_MIB} MiB 的 $SWAP_FILE")$(
    [[ -z $REUSE_SWAP && $ROOT_FSTYPE == btrfs ]] && echo "，并在顶层（subvolid=5）建子卷 @$(basename -- "$SWAP_MOUNT") 后用 subvol=/@$(basename -- "$SWAP_MOUNT") 写入 fstab"
  )
  2. 向 $BOOTLOADER 配置写入 resume=UUID=<swap 所在文件系统的 UUID> resume_offset=<自动计算>
  3. 写 $SLEEP_CONF（HibernateDelaySec=$HIBERNATE_DELAY）
  4. 写 $LOGIND_CONF（电源键$([[ $IS_LAPTOP == 1 ]] && echo '、合盖') → suspend-then-hibernate）
去掉 --check 即执行。
EOF
  exit 0
fi

TARGET_SWAP=${REUSE_SWAP:-$SWAP_FILE}

# 已经跑过一次就不再折腾引导（--force 可跳过这个判断）
if ((!FORCE)) && already_configured; then
  exit 0
fi

log "1/6 准备 swap 存储（btrfs 建顶层 @swap 子卷并挂载）"
if [[ -n $REUSE_SWAP ]]; then
  echo "复用已有硬盘 swap：$REUSE_SWAP（不新建 swap、不改 fstab）"
else
  if [[ $ROOT_FSTYPE == btrfs ]]; then
    btrfs_ensure_swap_subvol "$SWAP_MOUNT"

    # 必须先把子卷挂上，否则下面创建的 swapfile 会写到未挂载的空目录（@ 里），
    # 而不是子卷里 —— 那样既不隔离快照，resume_offset 也会算在错误的文件系统上。
    if ! mountpoint -q -- "$SWAP_MOUNT"; then
      # 挂载点目录要先有：子卷建在顶层，不会顺带创建 /swap 这个目录
      install -d -m 755 -- "$SWAP_MOUNT"
      # 先用 -o 显式挂一次，避免依赖 fstab 是否已经写好
      mount -o "subvol=$SUBVOL_PATH,noatime,nodatacow" -- "$ROOT_DEV" "$SWAP_MOUNT" ||
        die "挂载子卷 $SUBVOL_PATH 到 $SWAP_MOUNT 失败"
    fi
    [[ $(findmnt -nro FSTYPE --target "$SWAP_MOUNT") == btrfs ]] ||
      die "$SWAP_MOUNT 挂载后不是 btrfs"
    echo "  $SWAP_MOUNT 已挂载（subvol=$SUBVOL_PATH）"
  fi

  log "创建并启用 swap"
  create_swap "$SWAP_FILE"
  if ! swap_active "$SWAP_FILE"; then
    # 显式带优先级：swapon <文件> 不一定读 fstab 里的 pri=
    swapon --priority "$SWAP_PRI" -- "$SWAP_FILE" ||
      die "swapon $SWAP_FILE 失败"
  fi
fi
swapon --show

# 优先级：数值越大越先用。硬盘 swap 要小于 zram(100)，平时先用 zram；
# zram 空间不足时硬盘 swap 仍会参与普通换页，不只是休眠落盘目标。
# systemd 选择休眠镜像时会排除 zram 设备，无需预先 swapoff zram。
# /proc/swaps 列：Filename Type Size Used Priority
local_prio=$(awk -v f="${REUSE_SWAP:-$SWAP_FILE}" 'NR > 1 && $1 == f { print $5 }' /proc/swaps)
zram_prio=$(awk 'NR > 1 && $1 ~ /^\/dev\/zram/ { if ($5 + 0 > best) best = $5 + 0 } END { print best + 0 }' /proc/swaps)
if [[ -z $local_prio ]]; then
  warn "在 /proc/swaps 里找不到 ${REUSE_SWAP:-$SWAP_FILE}"
elif ((zram_prio > 0)) && ((local_prio < zram_prio)); then
  echo "swap 优先级：硬盘 ${local_prio} < zram ${zram_prio}（符合预期，平时先用 zram）"
elif ((zram_prio > 0)); then
  warn "硬盘 swap 优先级（$local_prio）不低于 zram（$zram_prio），平时会优先写硬盘；如需先用 zram，把 SWAP_PRI 改小"
else
  echo "swap 优先级：${local_prio}（本机无 zram）"
fi

log "2/6 提交 swap 的持久化配置（fstab）"
if [[ -z $REUSE_SWAP ]]; then
  if [[ $ROOT_FSTYPE == btrfs ]]; then
    # btrfs 的 per-subvolume 挂载选项在较新内核上不一定反映到 findmnt，
    # 真正的保证是文件的 +C 属性；两者都查，都不满足才是问题
    if [[ $(findmnt -nro OPTIONS --target "$SWAP_MOUNT") != *nodatacow* ]]; then
      if ! lsattr -d -- "$SWAP_FILE" 2>/dev/null | awk '{print $1}' | grep -q 'C'; then
        die "$SWAP_MOUNT 挂载选项缺 nodatacow，且 $SWAP_FILE 没有 +C 属性 —— btrfs 无法把它当 swap"
      fi
      echo "  挂载选项未显示 nodatacow，但 $SWAP_FILE 有 +C 属性，符合要求"
    fi
    fstab_ensure \
      "UUID=$ROOT_UUID $SWAP_MOUNT btrfs subvol=$SUBVOL_PATH,noatime,nodatacow 0 0" \
      "$SWAP_FILE none swap defaults,pri=$SWAP_PRI 0 0"
  else
    fstab_ensure "$SWAP_FILE none swap defaults,pri=$SWAP_PRI 0 0"
  fi
  systemctl daemon-reload
fi

log "3/6 计算 resume 参数"
if [[ -n $REUSE_SWAP && -b $REUSE_SWAP ]]; then
  # 分区/块设备 swap：用它自己的 swap UUID，不需要 resume_offset
  RESUME_UUID=$(blkid -s UUID -o value -- "$REUSE_SWAP") ||
    die "读不到 $REUSE_SWAP 的 UUID"
  RESUME_PARAMS="resume=UUID=$RESUME_UUID"
else
  swap_path=${REUSE_SWAP:-$SWAP_FILE}
  # resume_offset 是相对“承载 swap 文件的文件系统”的偏移，不是相对根设备：
  # swap 文件完全可能落在独立的 /home 或独立 btrfs 上。
  RESUME_UUID=$(findmnt -nro UUID --target "$swap_path")
  [[ -n $RESUME_UUID ]] || die "读不到 $swap_path 所在文件系统的 UUID"
  RESUME_OFFSET=$(swapfile_offset "$swap_path") ||
    die "算不出 $swap_path 的物理偏移（resume_offset）"
  [[ $RESUME_OFFSET =~ ^[0-9]+$ ]] ||
    die "无效的 resume_offset：'$RESUME_OFFSET'"
  RESUME_PARAMS="resume=UUID=$RESUME_UUID resume_offset=$RESUME_OFFSET"
fi
echo "$RESUME_PARAMS"

log "4/6 确认 initramfs 能 resume"
NEED_INITRAMFS_REBUILD=0
ensure_initramfs_resume
if ((NEED_INITRAMFS_REBUILD)); then
  log "重建 initramfs（补 resume hook）"
  # 绝对路径绕过 /usr/local/bin/mkinitcpio 那个会弹交互提问的 wrapper
  /usr/bin/mkinitcpio -P
fi

log "5/6 写入内核参数并更新引导"
apply_cmdline

log "6/6 配置 systemd 睡眠策略与按键"
write_sleep_conf
warn_on_manual_overrides
write_logind_conf

# ---------------------------------------------------------------------- 自检

log "自检"
fail=0

if swap_active "$TARGET_SWAP"; then
  echo "✓ $TARGET_SWAP 已启用（优先级 ${local_prio:-?}）"
else
  echo "✗ $TARGET_SWAP 未启用" >&2
  fail=1
fi

case $BOOTLOADER in
  limine) CMDLINE_FILE=$LIMINE_CONF ;;
  grub) CMDLINE_FILE=$GRUB_CONF ;;
  uki) CMDLINE_FILE=$UKI_CMDLINE ;;
  *) CMDLINE_FILE= ;;
esac
if [[ -n $CMDLINE_FILE ]] && grep -q -- "$RESUME_PARAMS" "$CMDLINE_FILE"; then
  echo "✓ $CMDLINE_FILE 含 $RESUME_PARAMS"
elif [[ $BOOTLOADER == uki && -n ${UKI_OUTPUT-} ]]; then
  echo "✓ UKI 已验证含 $RESUME_PARAMS"
else
  echo "✗ 引导配置里找不到完整 resume 参数，请手动检查" >&2
  fail=1
fi

if grep -qx "HibernateDelaySec=$HIBERNATE_DELAY" "$SLEEP_CONF"; then
  echo "✓ $SLEEP_CONF"
else
  echo "✗ $SLEEP_CONF 内容不符" >&2
  fail=1
fi

if grep -qx 'HandlePowerKey=suspend-then-hibernate' "$LOGIND_CONF"; then
  echo "✓ $LOGIND_CONF"
else
  echo "✗ $LOGIND_CONF 内容不符" >&2
  fail=1
fi
if ((IS_LAPTOP)) && ! grep -qx 'HandleLidSwitch=suspend-then-hibernate' "$LOGIND_CONF"; then
  echo "✗ 笔记本但缺少合盖配置" >&2
  fail=1
fi

if [[ $(</sys/power/resume) == 0:0 ]]; then
  echo "… /sys/power/resume 仍为 0:0：resume= 只在下次启动时被内核读取，重启后应变成 <major>:<minor>"
fi

if ((fail)); then
  echo
  echo "自检未通过。已做的修改与备份："
  echo "  /etc/fstab.bak-*  ${LIMINE_CONF}.pre-hibernate 等（见上面输出）"
  exit 1
fi

# 记录“已配置”，供下次执行时跳过
state_write

# ----------------------------------------------------------------- 回滚脚本

cat <<EOF

=== 完成，需要重启生效（resume= 只在启动时读取）===

重启后验证：
  cat /sys/power/resume                 应为 <major>:<minor>，不是 0:0
  cat /proc/swaps                       应有 $TARGET_SWAP
  systemd-analyze cat-config systemd/logind.conf | grep -E 'Handle(PowerKey|LidSwitch)='
  systemctl hibernate                   直接落盘断电，再开机应回到原会话
  按一下电源键                           先挂起，${HIBERNATE_DELAY} 后被 RTC 唤醒并落盘断电

查日志：
  journalctl -b -1 -u systemd-hibernate.service
  journalctl -b | grep -iE 'PM: (Image|Not enough free swap)'

注意：
  * 不要靠 systemctl restart systemd-logind 让按键配置生效（会波及图形会话），重启即可。
  * DMS 的「Suspend behavior」管的是空闲自动挂起，本脚本没动它；想让空闲也走同一条
    链路，在 DMS → Power & Sleep 里选 “Suspend then hibernate”。
  * 挂起期间被手动唤醒后，${HIBERNATE_DELAY} 计时会重新开始（RTC 闹钟每次挂起重设）。

备份（只在第一次修改前生成，重跑不会覆盖）：
EOF
for f in "$LIMINE_CONF" "$GRUB_CONF" "$UKI_CMDLINE" "$MKINITCPIO_CONF" "$SLEEP_CONF" "$LOGIND_CONF"; do
  [[ -e $f.pre-hibernate ]] && echo "  $f.pre-hibernate"
done

echo
echo "回滚："
if ((CREATED_SWAP)); then
  echo "  sudo swapoff $SWAP_FILE"
fi
echo "  sudo rm -f $SLEEP_CONF $LOGIND_CONF"
if ((CREATED_SUBVOL)); then
  echo "  sudo umount $SWAP_MOUNT"
  echo "  sudo btrfs subvolume delete $SWAP_MOUNT"
fi
echo "  sudo sed -i '\|^$FSTAB_BEGIN\$|,\|^$FSTAB_END\$|d' /etc/fstab"
if ((CREATED_SWAP)); then
  echo "  sudo rm -f $SWAP_FILE"
fi
echo "  sudo systemctl daemon-reload"
case $BOOTLOADER in
  limine) echo "  然后 sudo limine-update" ;;
  grub) echo "  然后 sudo mkinitcpio -P && sudo grub-mkconfig -o /boot/grub/grub.cfg" ;;
  uki) echo "  然后 sudo mkinitcpio -P" ;;
esac
cat <<'RB'
（各文件的原始版本在 *.pre-hibernate，可直接对比或还原）
RB

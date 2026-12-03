#!/usr/bin/env bash
# 让 WPS Office 在 fcitx5 下可以输入中文。
# 参考: https://wiki.archlinuxcn.org/wiki/WPS_Office
#
# 做法：在 /usr/bin/wps 的 gOpt= 行后导出
#   export GTK_IM_MODULE=fcitx
#   export QT_IM_MODULE=fcitx5
#   XMODIFIERS=@im=fcitx 走 ~/.config/environment.d/im.conf（所有 Xwayland 程序共用）
#
# 为何不全局部/不全全局：niri 支持 wayland text-input，原生 Wayland 程序不需要
# 任何 IM 变量（wiki 明确不要全局设 GTK_IM_MODULE）；WPS 只能用 X11 + im module，
# 所以单独为它保持这两个变量。
#
# 升级问题：/usr/bin/wps 属于 wps-office-cn，pacman 升级会覆盖它，补丁会丢失。
#   因此本脚本会把自身安装为 /usr/local/bin/wps-office-patch，并注册
#   /etc/pacman.d/hooks/95-wps-office-fcitx5.hook，升级 wps-office* 后自动重打补丁。
#   修补是幂等的（有标记块或两个变量已存在就跳过），可反复执行。
#
# 用法：
#   ./configure-wps.sh             打补丁 + 安装/更新 hook（需要 root，会自动 sudo）
#   ./configure-wps.sh --patch-only 只打补丁，不装 hook（hook 自己这样调用）
set -euo pipefail

SELF=$(readlink -f -- "${BASH_SOURCE[0]}")
TARGET=${WPS_SCRIPT_TARGET:-/usr/bin/wps}
PAYLOAD=${WPS_PATCH_PAYLOAD:-/usr/local/bin/wps-office-patch}
HOOK=${WPS_PATCH_HOOK:-/etc/pacman.d/hooks/95-wps-office-fcitx5.hook}

MARK_BEGIN="# >>> system-setup: fcitx5 输入法 >>>"
MARK_END="# <<< system-setup: fcitx5 输入法 <<<"
# WPS 内置的 Qt 只有 X11 平台插件（office6/qt/plugins/platforms/libqxcb.so），
# 必然跑在 Xwayland 上，只能用 im module，所以只给 WPS 局部设这两个。
# XMODIFIERS（XIM）留给所有 Xwayland 程序共用，见
# ~/.config/environment.d/im.conf（由 chezmoi 管理）。
BLOCK="$MARK_BEGIN
export GTK_IM_MODULE=fcitx
export QT_IM_MODULE=fcitx5
$MARK_END
"

usage() {
  sed -n '3,20p' "$SELF" | sed 's/^# \{0,1\}//'
}

PATCH_ONLY=0
while (($# > 0)); do
  case $1 in
    --patch-only) PATCH_ONLY=1 ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "未知参数：$1（--help 查看用法）" >&2
      exit 2
      ;;
  esac
  shift
done

# 按实际需要提权：只有目标文件 / hook 目录不可写时才 sudo
need_root() {
  [[ -e $TARGET && ! -w $TARGET ]] && return 0
  ((PATCH_ONLY)) && return 1
  [[ -e $PAYLOAD && ! -w $PAYLOAD ]] && return 0
  local d
  d=$(dirname -- "$HOOK")
  while [[ ! -e $d ]]; do d=$(dirname -- "$d"); done
  [[ -w $d ]] || return 0
  return 1
}

if need_root && ((EUID != 0)); then
  echo "需要 root 修改 $TARGET / $PAYLOAD / $HOOK，使用 sudo 重新执行…"
  exec sudo -- "$SELF" "$@"
fi

# 两个输入法变量是否都已存在（兼容手工添加过的情况，不重复插入）
has_im_env() {
  local f=$1
  grep -qE '^[[:space:]]*export[[:space:]]+GTK_IM_MODULE=' "$f" &&
    grep -qE '^[[:space:]]*export[[:space:]]+QT_IM_MODULE=' "$f"
}

patch_target() {
  local f=$1 line tmp mode
  if [[ ! -f $f ]]; then
    echo "跳过 $f：文件不存在（未安装 wps-office-cn？）"
    return 1
  fi
  if grep -qF -- "$MARK_BEGIN" "$f" || has_im_env "$f"; then
    echo "跳过 $f：已修补"
    return 1
  fi

  # 插入点：gOpt= 行之后；若脚本没有该行则退化为 shebang 之后
  line=$(grep -n -m1 '^gOpt=' "$f" | cut -d: -f1 || true)
  [[ -n $line ]] || line=1

  tmp=$(mktemp)
  trap 'rm -f -- "${tmp:-}"' EXIT
  BLOCK=$BLOCK awk -v n="$line" '{ print } NR == n { printf "%s", ENVIRON["BLOCK"] }' "$f" >"$tmp"

  mode=$(stat -c %a "$f")
  install -m "$mode" -- "$tmp" "$f"
  rm -f -- "$tmp"
  trap - EXIT

  if ! has_im_env "$f" || ! bash -n "$f"; then    echo "错误：$f 修补后校验失败" >&2
    exit 1
  fi
  echo "已修补 $f（gOpt= 行后注入 fcitx5 环境变量）"
  return 0
}

install_hook() {
  local tmp
  # hook 由 pacman 以 root 身份执行，补丁程序放在 /usr/local/bin 更稳妥
  install -Dm755 -- "$SELF" "$PAYLOAD"

  tmp=$(mktemp)
  cat >"$tmp" <<EOF
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = wps-office*

[Action]
Description = 重新为 WPS 注入 fcitx5 输入法环境变量...
When = PostTransaction
Exec = $PAYLOAD --patch-only
EOF
  install -Dm644 -- "$tmp" "$HOOK"
  rm -f -- "$tmp"

  echo "已安装 pacman hook：$HOOK"
  echo "  → 升级 wps-office* 后自动执行：$PAYLOAD --patch-only"
}

echo "=== 修补 WPS 启动脚本（$TARGET） ==="
patched=0
if patch_target "$TARGET"; then
  patched=1
fi

if ((!PATCH_ONLY)); then
  install_hook
fi

if ((patched)); then
  echo "完成：已修补，重新启动 WPS 生效。"
else
  echo "完成：无需修补（已是最新）。"
fi

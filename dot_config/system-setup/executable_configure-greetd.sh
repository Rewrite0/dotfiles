#!/usr/bin/env bash
# 安装并配置 dms-greeter（Dux Shell 风格的 greetd 登录界面），替换掉原来的 lightdm。
#
# 依赖：dux-greeter-bin（见 pkg-aur.txt，由 install-packages.sh 安装）
#
# 前置顺序（setup.sh 保证）：install-packages.sh → configure-wps.sh → 本脚本
# 本脚本会碰到：
#   /etc/greetd/config.toml   greetd 主配置
#   /etc/greetd/niri/         从 ~/.config/niri/config.kdl 提取的 greeter 合成器配置
#   /var/cache/dms-greeter/   greeter 缓存 + 本用户的主题槽
#   /etc/pam.d/greetd         仅在你开启指纹/U2F 时才新增 DMS 托管块
#   你的账号加入 greeter 组
#
# 回滚：dms-greeter uninstall（会还原上一个 display manager）
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

log() { printf '\n=== %s ===\n' "$*"; }

command -v dms-greeter >/dev/null 2>&1 || {
  echo "错误：找不到 dms-greeter，请先运行 ./install-packages.sh（需安装 dux-greeter-bin）" >&2
  exit 1
}

command -v niri >/dev/null 2>&1 || {
  echo "错误：dms-greeter 需要一个合成器来承载登录界面，未检测到 niri" >&2
  exit 1
}

# 1. 装 greetd + 写 /etc/greetd/config.toml + 关掉冲突的 DM + enable greetd
#
# 注意：不要加 sudo。install 内部按需自行提权（sudo/doas/run0），
# 用 sudo 跑会让组权限和 ACL 落在 root 上，反而坏掉。
log "dms-greeter install"
dms-greeter install --yes

# 2. 把 DMS 的主题/配色/壁纸同步给 greeter（--yes 跳过所有提问）
#
# 壁纸沿用桌面壁纸，不需要单独配置：DMS 2.x 已移除 greeterWallpaperPath，
# 登录界面直接跟随 session.json 里的 monitorWallpapers。
# --profile 是登录界面里手动「关联」按钮的等价物；完整 sync 已经包含
# 本用户的槽位，正常无需再跑。仅当 sync 因组权限未生效而漏建时兜底。
if ! dms-greeter status 2>/dev/null | grep -q 'users/'"$USER"'/'; then
  log "补建本用户主题槽"
  sg greeter -c 'dms-greeter sync --profile' || \
    echo "警告：per-user 槽同步失败，注销重登后手动执行：dms-greeter sync --profile" >&2
fi

# 3. 自检
log "dms-greeter status"
status_out="$(dms-greeter status 2>&1 || true)"
printf '%s\n' "$status_out"

if printf '%s\n' "$status_out" | grep -q '✗'; then
  cat >&2 <<'EOF'

⚠ 上面的 ✗ 项需要处理。
最常见原因是 greeter 组成员身份要重新登录才生效：
  注销重新登录（或重启）后执行  dms-greeter sync
其它常见问题：
  合成器缺失      确认 niri 可用（pacman -S niri）
  壁纸读不到      确认壁纸在 ~/ 下且 sync 已授予 greeter 读权限
EOF
  exit 1
fi

cat <<'EOF'

=== 完成 ===
greeter 已接管 display-manager.service，原来的 lightdm 已被 disable。

立即可看效果（会切换到 tty1 的登录界面）：
  sudo systemctl start greetd

或直接重启。

常用命令：
  dms-greeter status        查看配置/同步状态
  dms-greeter sync          桌面主题改了之后重新同步
  sudo systemctl disable --now greetd && sudo systemctl enable --now lightdm
                            临时切回 lightdm（需仍装该包）
EOF

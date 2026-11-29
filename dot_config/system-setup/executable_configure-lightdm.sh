#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

CONF=/etc/lightdm/lightdm-gtk-greeter.conf

# 壁纸目标位置由配置里的 background 项决定
BG=$(sed -n 's/^[[:space:]]*background[[:space:]]*=[[:space:]]*//p' \
  lightdm/lightdm-gtk-greeter.conf | head -1)
: "${BG:?lightdm-gtk-greeter.conf 里没有 background 项}"

[ -e "$CONF" ] && sudo cp -a -- "$CONF" "$CONF.bak"
[ -e "$BG" ]   && sudo cp -a -- "$BG" "$BG.bak"

sudo cp -- lightdm/dmbg.png "$BG"
sudo cp -- lightdm/lightdm-gtk-greeter.conf "$CONF"

echo "完成。重启 lightdm 生效：sudo systemctl restart lightdm"

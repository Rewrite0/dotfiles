#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_FILE="$SCRIPT_DIR/pkg-repo.txt"
AUR_FILE="$SCRIPT_DIR/pkg-aur.txt"

read_pkgs() {
  local file="$1"
  if [[ ! -f "$file" ]]; then
    return 0
  fi
  sed -E 's/#.*//; s/^[[:space:]]+//; s/[[:space:]]+$//; /^[[:space:]]*$/d' "$file"
}

mapfile -t repo_pkgs < <(read_pkgs "$REPO_FILE")
mapfile -t aur_pkgs < <(read_pkgs "$AUR_FILE")

if ((${#repo_pkgs[@]} > 0)); then
  echo "=== 安装官方仓库软件包 (${#repo_pkgs[@]}) ==="
  printf '  %s\n' "${repo_pkgs[@]}"
  sudo pacman -Syu --needed -- "${repo_pkgs[@]}"
else
  echo "跳过官方仓库包：未找到 $REPO_FILE 或内容为空。"
fi

if ((${#aur_pkgs[@]} > 0)); then
  aur_helper=""
  if command -v yay >/dev/null 2>&1; then
    aur_helper="yay"
  elif command -v paru >/dev/null 2>&1; then
    aur_helper="paru"
  fi

  if [[ -z "$aur_helper" ]]; then
    echo "警告：检测到 ${#aur_pkgs[@]} 个 AUR 软件包，但未安装 yay 或 paru，已跳过 AUR 安装。" >&2
    printf '  %s\n' "${aur_pkgs[@]}"
  else
    echo "=== 使用 $aur_helper 安装 AUR 软件包 (${#aur_pkgs[@]}) ==="
    printf '  %s\n' "${aur_pkgs[@]}"
    "$aur_helper" -S --needed -- "${aur_pkgs[@]}"
  fi
else
  echo "跳过 AUR 包：未找到 $AUR_FILE 或内容为空。"
fi

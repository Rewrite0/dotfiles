#!/usr/bin/env bash
# 图形会话（niri + DMS）与登录界面用中文，/etc/locale.conf 固定为英文。
#
# 会修改：
#   /etc/locale.conf                                     LANG=<系统语言>
#   /etc/locale.gen + locale-gen                         启用 zh_CN.UTF-8、en_US.UTF-8
#   /etc/profile.d/50-graphical-locale.sh                Wayland 会话与 greeter 会话设中文
#
# 需重启生效。回滚：
#   sudo rm -f /etc/profile.d/50-graphical-locale.sh
set -euo pipefail

GRAPHICAL_LANG=${GRAPHICAL_LANG:-zh_CN.UTF-8}
GRAPHICAL_LANGUAGE=${GRAPHICAL_LANGUAGE:-zh_CN:zh}
SYSTEM_LANG=${SYSTEM_LANG:-en_US.UTF-8}

LOCALE_CONF=${LOCALE_CONF:-/etc/locale.conf}
LOCALE_GEN=${LOCALE_GEN:-/etc/locale.gen}
GRAPHICAL_PROFILE=${GRAPHICAL_PROFILE:-/etc/profile.d/50-graphical-locale.sh}

# 路径被覆盖时按测试模式处理：不提权，不改真实服务
SYSTEM_MODE=0
[[ $LOCALE_CONF == /etc/locale.conf ]] && SYSTEM_MODE=1

SELF=$(readlink -f -- "${BASH_SOURCE[0]}")

log() { printf '\n=== %s ===\n' "$*"; }
warn() { printf '警告：%s\n' "$*" >&2; }

usage() {
  cat <<'EOF'
用法：configure-locale.sh

将图形会话设为中文，把 /etc/locale.conf 固定为英文。

可覆盖的环境变量：
  GRAPHICAL_LANG      图形会话 LANG（默认 zh_CN.UTF-8）
  GRAPHICAL_LANGUAGE  图形会话 LANGUAGE（默认 zh_CN:zh）
  SYSTEM_LANG         系统 LANG（默认 en_US.UTF-8）
  LOCALE_CONF         被测文件路径（默认 /etc/locale.conf，改成其它路径即进入测试模式）
  LOCALE_GEN          locale.gen 路径（默认 /etc/locale.gen）
  GRAPHICAL_PROFILE   profile 路径（默认 /etc/profile.d/50-graphical-locale.sh）
EOF
}

case ${1-} in
  -h | --help)
    usage
    exit 0
    ;;
  '') ;;
  *)
    echo "未知参数：$1（--help 查看用法）" >&2
    exit 2
    ;;
esac

if ((SYSTEM_MODE && EUID != 0)); then
  echo "需要 root 写入 $LOCALE_CONF / $GRAPHICAL_PROFILE，使用 sudo 重新执行…"
  exec sudo -- "$SELF" "$@"
fi

# ---------------------------------------------------------------- 1. locale 生成

ensure_locale_generated() {
  local lang=$1 line
  if locale -a | grep -qx -- "${lang%%.*}.utf8"; then
    echo "已生成：${lang}"
    return 0
  fi
  if [[ ! -f $LOCALE_GEN ]]; then
    warn "$LOCALE_GEN 不存在，无法自动生成 $lang"
    return 1
  fi
  line=$(grep -m1 -E "^#[[:space:]]*${lang}[[:space:]]+UTF-8" "$LOCALE_GEN" || true)
  if [[ -n $line ]]; then
    sed -i -E "0,/^#[[:space:]]*${lang}[[:space:]]+UTF-8/s//${lang} UTF-8/" "$LOCALE_GEN"
    echo "已在 $LOCALE_GEN 启用：${lang}"
  elif ! grep -qE "^${lang}[[:space:]]+UTF-8" "$LOCALE_GEN"; then
    printf '%s UTF-8\n' "$lang" >>"$LOCALE_GEN"
    echo "已在 $LOCALE_GEN 追加：${lang}"
  fi
  locale-gen >/dev/null
  locale -a | grep -qx -- "${lang%%.*}.utf8" || {
    warn "locale-gen 后仍找不到 $lang"
    return 1
  }
  echo "已生成：${lang}"
}

# ------------------------------------------------------- 2. 系统 locale 固定为英文

ensure_conf_var() {
  local file=$1 key=$2 value=$3 tmp
  if [[ ! -f $file ]]; then
    printf '%s=%s\n' "$key" "$value" >"$file"
    return 0
  fi
  if [[ $(grep -cE "^${key}=" "$file") -eq 1 ]] && grep -qx -- "${key}=${value}" "$file"; then
    return 0
  fi
  tmp=$(mktemp)
  awk -v k="$key" -v v="$value" '
    $0 ~ "^"k"=" { if (!done) { print k"="v; done=1 } next }
    { print }
    END { if (!done) print k"="v }
  ' "$file" >"$tmp"
  install -m 644 -- "$tmp" "$file"
  rm -f -- "$tmp"
}

apply_system_locale() {
  local others
  if [[ -f $LOCALE_CONF ]] &&
    [[ $(grep -cE '^LANG=' "$LOCALE_CONF") -eq 1 ]] &&
    grep -qx -- "LANG=${SYSTEM_LANG}" "$LOCALE_CONF"; then
    echo "已是 LANG=${SYSTEM_LANG}，跳过"
    return 0
  fi
  if [[ -f $LOCALE_CONF ]]; then
    if ((SYSTEM_MODE)); then
      # localectl 会把文件重写为只含 LANG 一行
      others=$(grep -vE '^[[:space:]]*(#|$)' "$LOCALE_CONF" | grep -vE '^LANG=' || true)
      [[ -n $others ]] && warn "$LOCALE_CONF 里还有其它设置，将被重写为只含 LANG（已备份）"
    fi
    cp -p -- "$LOCALE_CONF" "${LOCALE_CONF}.bak-$(date +%Y%m%d%H%M%S)"
  fi
  if ((SYSTEM_MODE)) && command -v localectl >/dev/null 2>&1; then
    localectl set-locale "LANG=${SYSTEM_LANG}"
  else
    ensure_conf_var "$LOCALE_CONF" LANG "$SYSTEM_LANG"
  fi
}

# --------------------------------------------------- 3. 图形会话 locale（profile.d）

configure_graphical_profile() {
  local dir tmp
  dir=$(dirname -- "$GRAPHICAL_PROFILE")

  install -d -m 755 -- "$dir"
  tmp=$(mktemp)
  cat >"$tmp" <<EOF
# 由 system-setup/configure-locale.sh 生成，勿手改
# Wayland 桌面会话与 greetd 登录界面用中文；TTY/ssh 走 /etc/locale.conf 的英文
if [ "\${XDG_SESSION_TYPE-}" = wayland ]; then
    export LANG=${GRAPHICAL_LANG}
    export LANGUAGE=${GRAPHICAL_LANGUAGE}
elif [ -n "\${GREETD_SOCK-}" ]; then
    export LANG=${GRAPHICAL_LANG}
    export LANGUAGE=${GRAPHICAL_LANGUAGE}
fi
EOF
  install -m 644 -- "$tmp" "$GRAPHICAL_PROFILE"
  rm -f -- "$tmp"
  echo "已写入 $GRAPHICAL_PROFILE"
  return 0
}

# ------------------------------------------------------------------ 执行

log "1/3 确保 locale 已生成"
ensure_locale_generated "$GRAPHICAL_LANG"
ensure_locale_generated "$SYSTEM_LANG"

log "2/3 系统 locale 固定为英文（TTY/ssh/系统服务）"
apply_system_locale
echo "LANG=${SYSTEM_LANG}"

log "3/3 图形会话 locale 设为中文（profile.d）"
configure_graphical_profile

# ------------------------------------------------------------------ 自检

log "自检"
fail=0
if [[ $(grep -cE "^LANG=" "$LOCALE_CONF") -eq 1 ]] && grep -qx -- "LANG=${SYSTEM_LANG}" "$LOCALE_CONF"; then
  echo "✓ $LOCALE_CONF: LANG=${SYSTEM_LANG}"
else
  echo "✗ $LOCALE_CONF 不是预期的 LANG=${SYSTEM_LANG}" >&2
  fail=1
fi

if [[ $(grep -c -- "export LANG=${GRAPHICAL_LANG}" "$GRAPHICAL_PROFILE" 2>/dev/null) -eq 2 ]] &&
  grep -q -- 'XDG_SESSION_TYPE-}" = wayland' "$GRAPHICAL_PROFILE" &&
  grep -q -- 'GREETD_SOCK-' "$GRAPHICAL_PROFILE"; then
  echo "✓ $GRAPHICAL_PROFILE"
else
  echo "✗ $GRAPHICAL_PROFILE 内容不符预期" >&2
  fail=1
fi

if [[ -n ${LC_ALL-} ]]; then
  warn "当前 shell 设了 LC_ALL=${LC_ALL}，会覆盖 LANG"
fi

if ((fail)); then
  exit 1
fi

cat <<'EOF'

=== 完成，重启后生效 ===

验证：
  图形会话  echo $LANG
            systemctl --user show-environment | grep LANG
  登录界面  应为中文
  Ctrl+Alt+F2 登录后  echo $LANG

回滚：
  sudo rm -f /etc/profile.d/50-graphical-locale.sh
EOF

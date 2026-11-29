# ============================================================
# 环境变量与 PATH
# ------------------------------------------------------------
# fish 从 conf.d/*.fish 按文件名顺序加载，这里负责会话环境。
# PATH 用 --path 直接改全局 PATH，不写 fish_variables
# （那个文件是运行时产物，不入库）。
# ============================================================

# ~/.local/bin 是 pipx / cargo / 各类 *-bin 安装器的默认落点
fish_add_path --path $HOME/.local/bin

# Android SDK，gradle / Android Studio 会读
set -gx ANDROID_HOME $HOME/Android/Sdk

# pnpm 全局安装目录
set -gx PNPM_HOME $HOME/.local/share/pnpm
fish_add_path --path --append $PNPM_HOME

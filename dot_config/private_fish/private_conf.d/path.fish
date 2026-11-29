# ============================================================
# PATH
# ------------------------------------------------------------
# ~/.local/bin 是 pipx / cargo / 各类 *-bin 安装器的默认落点。
# fish_add_path 默认写入 universal 变量 fish_user_paths，
# 持久化在 ~/.config/fish/fish_variables（已纳入 chezmoi 管理）。
# 目录不存在时 fish_add_path 会自动忽略，无需额外判断。
# ============================================================

fish_add_path $HOME/.local/bin

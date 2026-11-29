# ============================================================
# 环境变量与 PATH
# ------------------------------------------------------------
# fish 从 conf.d/*.fish 按文件名顺序加载，这里负责会话环境。
# PATH 用 --path 直接改全局 PATH，不写 fish_variables
# （那个文件是运行时产物，不入库）。
# ============================================================

# ~/.local/bin 是 pipx / cargo / 各类 *-bin 安装器的默认落点
fish_add_path --path $HOME/.local/bin

# pnpm 全局 bin 目录。pnpm 默认值就是 $XDG_DATA_HOME/pnpm/bin
# （即 $HOME/.local/share/pnpm/bin），因此无需设置 PNPM_HOME。
# 该目录必须在 PATH 中，否则 `pnpm add -g` 会报 ERR_PNPM_GLOBAL_BIN_DIR_NOT_IN_PATH。
fish_add_path --path --append $HOME/.local/share/pnpm/bin

# 旧版 pnpm 会把全局命令直接放在 pnpm 主目录下（eas、tsc、tsserver）
fish_add_path --path --append $HOME/.local/share/pnpm

# ~/.local/bin: pipx / cargo / 各类 *-bin 安装器的默认落点
fish_add_path --path $HOME/.local/bin

# 旧版 pnpm 的全局命令落点（eas / tsc / tsserver）
# 新版 $PNPM_HOME/bin 由 /usr/share/fish/vendor_conf.d/pnpm.fish 自动加入
fish_add_path --path --append $HOME/.local/share/pnpm

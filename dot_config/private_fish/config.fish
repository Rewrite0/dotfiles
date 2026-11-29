# ============================================================
# PATH
# ------------------------------------------------------------
# ~/.local/bin 是 pipx / cargo / 各类 *-bin 安装器的默认落点。
# 放在 PATH 最前面，让用户自己的程序优先于系统同名程序。
# 注意：这里用显式 set 而不是 fish_add_path，后者会写入
# ~/.config/fish/fish_variables（运行时状态文件），不适合纳管。
# ============================================================
if test -d $HOME/.local/bin
    contains $HOME/.local/bin $PATH
    or set -gx PATH $HOME/.local/bin $PATH
end

if status is-interactive
    # 交互式会话专用配置
end

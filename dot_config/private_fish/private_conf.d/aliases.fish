# ---- 输入压缩文件名直接解压 ----
function __suffix_extract --description '直接输入压缩包名即可解压'
    set -l f $argv[1]
    test -f $f; or return 1
    switch $f
        case '*.gz' '*.tgz'
            echo tar -xzvf -- (string escape -- $f)
        case '*.zip'
            echo unzip -- (string escape -- $f)
        case '*.bz2'
            echo tar -xjvf -- (string escape -- $f)
        case '*.rar'
            echo unrar x -- (string escape -- $f)
        case '*.7z'
            echo 7z x -- (string escape -- $f)
    end
end
abbr --add extract-archive --regex '.*\.(gz|tgz|zip|bz2|rar|7z)$' --function __suffix_extract

# ---- alias ----
alias s fastfetch
alias lg lazygit
alias ngi 'nvim .gitignore'
alias .. 'cd ..'
alias ... 'cd ../..'
alias la 'ls -a'
alias ll 'ls -al'
alias yz yazi
alias update 'sudo reflector --verbose --country China -l 10 --sort rate --save /etc/pacman.d/mirrorlist'

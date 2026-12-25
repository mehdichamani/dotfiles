function agy --description 'Run Antigravity CLI through the account dispatcher'
    set -l dispatcher "$HOME/.local/state/omarchy/agent-accounts/bin/agy"
    if test -x "$dispatcher"
        command "$dispatcher" $argv
    else
        command agy $argv
    end
end

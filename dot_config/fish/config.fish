# Environment Variables
test -d /usr/share/omarchy; and set -gx OMARCHY_PATH /usr/share/omarchy
set -gx EDITOR nvim 
set -gx VISUAL nvim

# pnpm
set -gx PNPM_HOME "$HOME/.local/share/pnpm"
if not contains "$PNPM_HOME" $PATH
    fish_add_path "$PNPM_HOME"
end
if not contains "$PNPM_HOME/bin" $PATH
    fish_add_path "$PNPM_HOME/bin"
end


# Disable the greeting
set -g fish_greeting

# user shell tools
if status is-interactive
    # Load persistent proxy state
    set -l proxy_state_file "$HOME/.config/proxy_state"
    if test -s "$proxy_state_file"
        set -l _p_val (cat "$proxy_state_file" 2>/dev/null)
        if test -n "$_p_val"
            set -gx http_proxy "$_p_val"; set -gx HTTP_PROXY "$_p_val"
            set -gx https_proxy "$_p_val"; set -gx HTTPS_PROXY "$_p_val"
            set -gx all_proxy "$_p_val"; set -gx ALL_PROXY "$_p_val"
            set -gx no_proxy "localhost,127.0.0.1,::1,localaddress,.local,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12"
            set -gx NO_PROXY "$no_proxy"
        end
    else
        set -e http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY GIT_SSH_COMMAND
    end

    # Load last-set Private DNS (termux-dot) state for the prompt
    set -l dot_state_file "$HOME/.config/dot_state"
    if test -s "$dot_state_file"
        set -l _d_val (string trim < "$dot_state_file" 2>/dev/null)
        if test -n "$_d_val"
            set -gx dot_state "$_d_val"
        else
            set -e dot_state
        end
    else
        set -e dot_state
    end

    # Detect Termius on Android (connecting locally to Termux OpenSSH via 127.0.0.1)
    set -l is_termius 0
    if test -n "$TERMUX_VERSION" -a -n "$SSH_CLIENT"
        set -l _ssh_ip (string split " " -- "$SSH_CLIENT")[1]
        if test "$_ssh_ip" = "127.0.0.1"
            set is_termius 1
        end
    end

    if test $is_termius -eq 0
        # starship (fish-specific config)
        set -gx STARSHIP_CONFIG ~/.config/starship.toml
        starship init fish | source
    end
    
    if type -q zoxide
        zoxide init --cmd cd fish | source
    end

    if type -q direnv
        direnv hook fish | source
    end

    if type -q mise
        mise activate fish | source
    end

    # fastfetch
    if test $is_termius -eq 0; and type -q fastfetch
        fastfetch
    end


    # Termux SSH Automation (start on local shell open, stop on exit)
    if test -n "$TERMUX_VERSION" # More reliable check than $PREFIX
        if not pgrep -f sshd >/dev/null
            echo "🚀 Starting SSH server..."
            sshd
        end

        # Stop SSH server only when exiting the LAST local Termux session
        if test -z "$SSH_CONNECTION"
            function __termux_cleanup_sshd --on-event fish_exit
                # Count local fish shells (excluding sub-shells attached to sshd-session)
                set -l local_sessions (pgrep -f "fish" | while read -l p
                    # Check if process is not a descendant of sshd
                    if not pstree -s $p 2>/dev/null | grep -q sshd
                        echo $p
                    end
                end)

                # If this is the only/last local fish session exiting, stop sshd
                if test (count $local_sessions) -le 1
                    pkill -f sshd >/dev/null 2>&1
                end
            end
        end
    end
end

set name_path "$HOME/.config/name"

if test -f $name_path
    read -l content < $name_path
    if test -z "$content"
        if status is-interactive
            set_color yellow
            echo "⚠️  WARNING: Starship name file is empty!"
            set_color normal
        end
        set -gx STARSHIP_ENV "notDefined"
    else
        set -gx STARSHIP_ENV $content
    end
else
    if status is-interactive
        set_color red
        echo "⚠️  WARNING: Starship name file not found at $name_path"
        set_color normal
    end
    set -gx STARSHIP_ENV "notDefined"
end


# Load aliases
if test -f ~/.config/fish/aliases.fish
    source ~/.config/fish/aliases.fish
end

# Auto-switch between project venv and global venv
function __auto_python_venv --on-variable PWD --description "Auto switch Python venvs"
    set -l dir $PWD
    set -l project_venv ""
    while test "$dir" != "/" -a -n "$dir"
        if test -f "$dir/.venv/bin/activate.fish"
            set project_venv "$dir/.venv"
            break
        else if test -f "$dir/venv/bin/activate.fish"
            set project_venv "$dir/venv"
            break
        end
        set dir (path dirname $dir)
    end

    if test -n "$project_venv"
        if test "$VIRTUAL_ENV" != "$project_venv"
            source "$project_venv/bin/activate.fish"
        end
    else
        if test -f "$HOME/.venv/bin/activate.fish"; and test "$VIRTUAL_ENV" != "$HOME/.venv"
            source "$HOME/.venv/bin/activate.fish"
        end
    end
end

__auto_python_venv

# Load centralized secrets from vault if available
if test -f "$HOME/.ssh/secrets/secrets.fish"
    source "$HOME/.ssh/secrets/secrets.fish"
end
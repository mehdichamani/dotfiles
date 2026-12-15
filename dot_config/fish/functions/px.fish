function px --description "Manage shell and system proxy configurations"
    set -l proxy_file "$HOME/.config/proxy_state"
    set -l old_proxy ""
    if test -s "$proxy_file"
        set old_proxy (cat "$proxy_file" 2>/dev/null)
    end

    # Run the core bash proxy script
    bash -c ". ~/.config/scripts/px.sh && px \"\$@\"" -- $argv

    # Sync environment variables to the active Fish session
    set -l new_proxy ""
    if test -s "$proxy_file"
        set new_proxy (cat "$proxy_file" 2>/dev/null)
        set -gx http_proxy "$new_proxy"; set -gx HTTP_PROXY "$new_proxy"
        set -gx https_proxy "$new_proxy"; set -gx HTTPS_PROXY "$new_proxy"
        set -gx all_proxy "$new_proxy"; set -gx ALL_PROXY "$new_proxy"
        set -gx no_proxy "localhost,127.0.0.1,::1,localaddress,.local,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12"
        set -gx NO_PROXY "$no_proxy"
    else
        set -e http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY GIT_SSH_COMMAND
    end

    # If the proxy changed and oc is running, restart it so it picks up the new env
    if test "$old_proxy" != "$new_proxy"
        if command -q tmux; and tmux has-session -t oc 2>/dev/null
            oc restart
        end
    end
end

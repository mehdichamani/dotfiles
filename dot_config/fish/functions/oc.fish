# OpenCode server lifecycle helper (tmux, cross-platform).
#
# Works the same on Omarchy and Termux. The server password lives outside the
# dotfiles repo in ~/.ssh/secrets/opencode.env (mode 0600). oc only reads it;
# if the file is missing, oc stops with instructions and never creates it.
#
# oc does NOT manage or detect proxies. It simply starts opencode with the same
# proxy variables that the current shell has (e.g. after `px`). After changing
# the proxy, run `oc restart` so the new environment is picked up.

function __oc_secret_file --description "Path to the OpenCode server password file"
    echo $HOME/.ssh/secrets/opencode.env
end

function __oc_password --description "Read the OpenCode server password from the vault file"
    set -l file (__oc_secret_file)

    if not test -f "$file"
        echo "oc: missing env file: $file" >&2
        echo "oc: create it (mode 600) with:" >&2
        echo "  mkdir -m 700 -p ~/.ssh/secrets" >&2
        echo "  printf 'OPENCODE_PASSWORD=yourpassword\\n' > ~/.ssh/secrets/opencode.env" >&2
        echo "  chmod 600 ~/.ssh/secrets/opencode.env" >&2
        return 1
    end

    # Parse instead of sourcing, so a tampered file cannot execute code.
    set -l line (string match -r '^OPENCODE_PASSWORD=.*' <"$file" | head -n 1)
    set -l password
    if test -n "$line"
        set password (string replace -r '^OPENCODE_PASSWORD=' '' -- "$line")
        set password (string replace -r '^"(.*)"$' '$1' -- "$password")
        set password (string replace -r "^'(.*)'\$" '$1' -- "$password")
        set password (string trim -- "$password")
    end

    test (stat -c '%a' "$file" 2>/dev/null) = 600; or chmod 600 -- "$file" 2>/dev/null

    if test -z "$password"
        echo "oc: OPENCODE_PASSWORD is empty/missing in $file" >&2
        return 1
    end

    echo $password
end

function __oc_bin --description "Resolve the opencode binary even in non-interactive shells"
    set -l bin (command -s opencode 2>/dev/null)
    if test -n "$bin"
        echo $bin
        return 0
    end

    # Non-interactive shells do not run `mise activate`; fall back to its shim.
    set -l shim $HOME/.local/share/mise/shims/opencode
    if test -x "$shim"
        echo $shim
        return 0
    end

    if set -q PREFIX; and test -x "$PREFIX/bin/opencode"
        echo $PREFIX/bin/opencode
        return 0
    end

    return 1
end

function __oc_http_code --description "Return the HTTP status code of the local server"
    curl -s -o /dev/null -m 2 -w '%{http_code}' -- $argv[1] 2>/dev/null
end

function __oc_ready --description "Wait until the web UI answers (200/302/401/403)"
    set -l url http://127.0.0.1:4096/
    for i in (seq 1 60)
        set -l code (__oc_http_code $url)
        if contains -- $code 200 302 401 403
            set -l pid (tmux list-panes -t oc -F '#{pane_pid}' 2>/dev/null | head -n 1)
            if test -n "$pid"; and kill -0 $pid 2>/dev/null
                return 0
            end
        end
        if not tmux has-session -t oc 2>/dev/null
            return 1
        end
        sleep 0.5
    end
    return 2
end

function __oc_print_status --description "Print a short status block"
    set -l port 4096
    set -l secret_file (__oc_secret_file)

    if not tmux has-session -t oc 2>/dev/null
        echo (set_color red)"○ oc is not running"(set_color normal)
        set -l code (__oc_http_code http://127.0.0.1:$port/)
        if contains -- $code 200 302 401 403
            echo (set_color yellow)"   Port $port is in use by another server (not managed by oc)"(set_color normal)
        end
        return 1
    end

    set -l pid (tmux list-panes -t oc -F '#{pane_pid}' | head -n 1)
    echo (set_color green)"● oc is running"(set_color normal)" (pid $pid, port $port)"
    echo "   Local: http://127.0.0.1:$port"
    echo "   Logs:  oc logs"
    if test -f "$secret_file"
        echo "   Secret: $secret_file ("(stat -c '%a' "$secret_file" 2>/dev/null)")"
    else
        echo (set_color yellow)"   Secret file missing: $secret_file"(set_color normal)
    end
end

function oc --description "Run a password-protected OpenCode server in a detached tmux session"
    set -l port 4096
    set -l host 0.0.0.0
    set -l url http://127.0.0.1:$port
    set -l secret_file (__oc_secret_file)

    set -l cmd start
    if test (count $argv) -gt 0
        set cmd $argv[1]
    end

    switch $cmd
        case start
            if not command -q tmux
                echo "oc: tmux is not installed" >&2
                return 1
            end

            set -l opencode_bin (__oc_bin)
            if test -z "$opencode_bin"
                echo "oc: opencode is not in PATH" >&2
                echo "oc: install it (mise/npm/official) or add it to PATH" >&2
                return 1
            end

            if tmux has-session -t oc 2>/dev/null
                echo (set_color yellow)"oc is already running — use 'oc restart' to apply a new proxy"(set_color normal)
                __oc_print_status
                return 0
            end

            # Refuse to start when something else already serves on this port.
            set -l pre (__oc_http_code $url/)
            if contains -- $pre 200 302 401 403
                echo "oc: port $port is already in use by another server" >&2
                echo "oc: stop it first, then run 'oc start'" >&2
                return 1
            end

            __oc_password >/dev/null; or return 1

            # Follow px: use the proxy that is already in the shell; if the
            # shell has none (e.g. launched from Super+A), mirror px's saved
            # state. oc never chooses or switches proxies itself.
            set -l proxy ""
            for v in http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY
                if set -q $v; and test -n "$$v"
                    set proxy $$v
                    break
                end
            end
            if test -z "$proxy"; and test -s "$HOME/.config/proxy_state"
                set proxy (cat "$HOME/.config/proxy_state" 2>/dev/null)
            end

            set -l no_proxy_val "localhost,127.0.0.1,::1,localaddress,.local,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12"

            # Variables are passed even when empty so a stale tmux server
            # environment cannot leak an old proxy into the server.
            set -l envargs \
                -e "http_proxy=$proxy" -e "HTTP_PROXY=$proxy" \
                -e "https_proxy=$proxy" -e "HTTPS_PROXY=$proxy" \
                -e "all_proxy=$proxy" -e "ALL_PROXY=$proxy" \
                -e "no_proxy=$no_proxy_val" -e "NO_PROXY=$no_proxy_val"

            # The password is sourced inside the session, so it never appears
            # in any process argument list.
            set -l bootstrap "set -a; . \"$secret_file\"; set +a; exec \"$opencode_bin\" serve --hostname $host --port $port"

            if not tmux new-session -d -s oc -c "$HOME" $envargs bash -c $bootstrap
                echo "oc: failed to create tmux session 'oc'" >&2
                return 1
            end

            if set -q TERMUX_VERSION; and command -q termux-wake-lock
                termux-wake-lock >/dev/null 2>&1
            end

            __oc_ready
            set -l ready $status
            if test $ready -ne 0
                if test $ready -eq 1
                    echo "oc: server exited during startup:" >&2
                else
                    echo "oc: server did not become ready at $url" >&2
                end
                tmux capture-pane -p -t oc 2>/dev/null | tail -n 20 >&2
                return 1
            end

            echo (set_color green)"✔ oc started"(set_color normal)
            echo "   Local:    $url"
            echo "   Attach:   oc logs"
            echo "   Password: oc password"

        case stop
            if not tmux has-session -t oc 2>/dev/null
                echo "oc: not running"
                return 0
            end
            set -l pid (tmux list-panes -t oc -F '#{pane_pid}' 2>/dev/null | head -n 1)
            tmux kill-session -t oc
            if test -n "$pid"; and kill -0 $pid 2>/dev/null
                kill -TERM $pid 2>/dev/null
                for i in (seq 1 10)
                    kill -0 $pid 2>/dev/null; or break
                    sleep 0.2
                end
                kill -KILL $pid 2>/dev/null
            end
            if set -q TERMUX_VERSION; and command -q termux-wake-unlock
                termux-wake-unlock >/dev/null 2>&1
            end
            echo "oc: stopped"

        case restart
            if tmux has-session -t oc 2>/dev/null
                tmux kill-session -t oc
                sleep 0.5
            end
            oc start

        case status
            __oc_print_status

        case open
            if not tmux has-session -t oc 2>/dev/null
                oc start; or return 1
            end
            if set -q TERMUX_VERSION
                termux-open-url $url
            else
                xdg-open $url >/dev/null 2>&1 &
            end
            # Never let the backgrounded launcher decide the exit status:
            # fish 4.x can return 1 here, which triggered a false "Failed" notification.
            return 0

        case logs attach
            if not tmux has-session -t oc 2>/dev/null
                echo "oc: not running — start it with: oc start" >&2
                return 1
            end
            tmux attach -t oc

        case password
            __oc_password

        case help --help -h
            echo "Usage: oc [command]"
            echo
            echo "  start      Start the server (default), following the shell proxy env"
            echo "  stop       Stop the server"
            echo "  restart    Restart (use this after changing the proxy with px)"
            echo "  status     Show session state"
            echo "  open       Start if needed and open the local web UI"
            echo "  logs       Attach to the tmux session (Ctrl-b d to detach)"
            echo "  password   Print the server password"
            echo
            echo "Server:       tmux session 'oc', http://127.0.0.1:$port"
            echo "Password:     $secret_file (read-only; must exist)"
            echo "Create it manually (mode 600) with:"
            echo "  mkdir -m 700 -p ~/.ssh/secrets"
            echo "  printf 'OPENCODE_PASSWORD=yourpassword\\n' > ~/.ssh/secrets/opencode.env"
            echo "  chmod 600 ~/.ssh/secrets/opencode.env"
            echo
            echo "oc does not manage proxies: it inherits px's shell environment."

        case '*'
            echo "oc: unknown command '$cmd' (try: oc help)" >&2
            return 1
    end
end

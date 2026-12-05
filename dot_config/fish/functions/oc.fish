# OpenCode server lifecycle helper.
#
# The server password lives OUTSIDE the dotfiles repo in
# ~/.ssh/secrets/opencode.env (mode 0600). This file must exist and contain
# OPENCODE_PASSWORD=...; `oc` will NOT create it.

function __oc_password --description "Read the OpenCode server password from the vault file"
    set -l file $HOME/.ssh/secrets/opencode.env

    if not test -f "$file"
        echo "oc: missing env file: $file" >&2
        echo "oc: create it (mode 600) with: OPENCODE_PASSWORD=yourpassword" >&2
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

function oc --description "Run a password-protected OpenCode server in a detached tmux session"
    set -l session oc
    set -l secret_file $HOME/.ssh/secrets/opencode.env
    set -l host 0.0.0.0
    set -l port 4096

    set -l cmd start
    if test (count $argv) -gt 0
        set cmd $argv[1]
        set -e argv[1]
    end

    switch $cmd
        case start
            if not command -q tmux
                echo "oc: tmux is not installed" >&2
                return 1
            end

            set -l opencode_bin (command -v opencode)
            if test -z "$opencode_bin"
                echo "oc: opencode is not in PATH" >&2
                return 1
            end

            if tmux has-session -t $session 2>/dev/null
                echo "oc: already running — attach with: tmux attach -t $session"
                return 1
            end

            __oc_password >/dev/null; or return 1

            if command -q ss
                set -l listener (ss -ltnpH "sport = :$port" 2>/dev/null | head -n 1)
                if test -n "$listener"
                    set -l owner (string match -r 'pid=([0-9]+)' -- $listener)
                    set -l who ""
                    if test (count $owner) -gt 1
                        set who " (pid $owner[2])"
                    end
                    echo "oc: port $port is already in use$who" >&2
                    echo "oc: stop the existing server first, then run 'oc start'" >&2
                    return 1
                end
            end

            # The password is read from the vault file by the child process, so
            # it never appears in any process argument list.
            set -l bootstrap "set -a; . \"$secret_file\"; set +a; exec \"$opencode_bin\" serve --hostname $host --port $port"

            if not tmux new-session -d -s $session -c "$HOME" -- bash -c $bootstrap
                echo "oc: failed to create tmux session '$session'" >&2
                return 1
            end

            # Give the server a moment to bind, then surface an early crash.
            sleep 1
            if not tmux has-session -t $session 2>/dev/null
                echo "oc: server exited during startup:" >&2
                tmux capture-pane -p -t $session 2>/dev/null | tail -n 20 >&2
                return 1
            end

            set -l lan_ip (ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}')
            set -l url "http://"$lan_ip":"$port
            if test -z "$lan_ip"
                set url "http://127.0.0.1:$port"
            end

            echo (set_color green)"✔ oc started"(set_color normal)
            echo "   URL:      $url"
            echo "   Local:    http://127.0.0.1:$port"
            echo "   Attach:   tmux attach -t $session"
            echo "   Password: oc password  (stored in $secret_file)"
            echo (set_color yellow)"   Note: bound to $host, reachable from your LAN."(set_color normal)

        case stop
            if not tmux has-session -t $session 2>/dev/null
                echo "oc: not running"
                return 0
            end
            tmux kill-session -t $session
            echo "oc: stopped"

        case restart
            if tmux has-session -t $session 2>/dev/null
                tmux kill-session -t $session
                sleep 0.5
            end
            oc start

        case status
            if tmux has-session -t $session 2>/dev/null
                set -l pid (tmux list-panes -t $session -F '#{pane_pid}' | head -n 1)
                echo (set_color green)"● oc is running"(set_color normal)" (pid $pid, port $port)"
                echo "   Attach: tmux attach -t $session"
            else
                echo (set_color red)"○ oc is not running"(set_color normal)
                return 1
            end
            if test -f "$secret_file"
                echo "   Secret: $secret_file ("(stat -c '%a' "$secret_file" 2>/dev/null)")"
            else
                echo (set_color yellow)"   Secret file missing: $secret_file"(set_color normal)
            end

        case attach
            if not tmux has-session -t $session 2>/dev/null
                echo "oc: not running — start it with: oc start" >&2
                return 1
            end
            tmux attach -t $session

        case password
            __oc_password

        case help --help -h
            echo "Usage: oc [command]"
            echo
            echo "  start      Start the server detached (default)"
            echo "  stop       Stop the server"
            echo "  restart    Restart the server"
            echo "  status     Show session state"
            echo "  attach     Attach to the tmux session"
            echo "  password   Print the server password"
            echo
            echo "Password file: $secret_file"
            echo "Create it manually (mode 600) with:"
            echo "  mkdir -m 700 -p ~/.ssh/secrets"
            echo "  printf 'OPENCODE_PASSWORD=yourpassword\n' > ~/.ssh/secrets/opencode.env"
            echo "  chmod 600 ~/.ssh/secrets/opencode.env"

        case '*'
            echo "oc: unknown command '$cmd' (try: oc help)" >&2
            return 1
    end
end

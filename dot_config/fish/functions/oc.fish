# OpenCode server lifecycle helper.
#
# The server password lives OUTSIDE the dotfiles repo in
# ~/.ssh/secrets/opencode.env (mode 0600, synced through the encrypted vault).
# It is generated on first use and is never written to the command line, so it
# cannot leak through `ps` / `tmux list-sessions`.

function __oc_write_password --description "Persist the OpenCode server password to the vault file"
    set -l file $argv[1]
    set -l value $argv[2]
    set -l dir (path dirname -- $file)

    if not test -d "$dir"
        mkdir -m 700 -p -- "$dir"
    end

    # Restrict the umask while the secret file is created.
    set -l old_umask (umask)
    umask 077
    printf 'OPENCODE_PASSWORD=%s\n' "$value" >"$file"
    set -l rc $status
    umask $old_umask

    chmod 600 -- "$file" 2>/dev/null

    if test $rc -ne 0
        echo "oc: could not write $file" >&2
        return 1
    end
end

function __oc_password --description "Read (or create) the OpenCode server password"
    set -l file $HOME/.ssh/secrets/opencode.env
    set -l password

    if test -f "$file"
        # Parse instead of sourcing, so a tampered file cannot execute code.
        set -l line (string match -r '^OPENCODE_PASSWORD=.*' <"$file" | head -n 1)
        if test -n "$line"
            set password (string replace -r '^OPENCODE_PASSWORD=' '' -- "$line")
            set password (string replace -r '^"(.*)"$' '$1' -- "$password")
            set password (string replace -r "^'(.*)'\$" '$1' -- "$password")
            set password (string trim -- "$password")
        end
        test (stat -c '%a' "$file" 2>/dev/null) = 600; or chmod 600 -- "$file" 2>/dev/null
    end

    if test -z "$password"
        # Migrate a password that is already exported in the environment.
        if set -q OPENCODE_PASSWORD; and test -n "$OPENCODE_PASSWORD"
            set password $OPENCODE_PASSWORD
        else if set -q OPENCODE_SERVER_PASSWORD; and test -n "$OPENCODE_SERVER_PASSWORD"
            set password $OPENCODE_SERVER_PASSWORD
        end

        if test -z "$password"
            if command -q openssl
                set password (openssl rand -hex 24)
            else
                set password (od -An -N24 -tx1 /dev/urandom | string replace -a ' ' '')
            end
        end

        __oc_write_password "$file" "$password"; or return 1
    end

    if test -z "$password"
        echo "oc: empty password in $file" >&2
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
            echo "Password file: $secret_file (created with a random value on first use)"

        case '*'
            echo "oc: unknown command '$cmd' (try: oc help)" >&2
            return 1
    end
end

# OpenCode server lifecycle helper (systemd user service).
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

function __oc_wait_ready --description "Wait for the OpenCode web UI to respond"
    set -l url $argv[1]
    set -l timeout $argv[2]
    test -n "$timeout"; or set timeout 30

    for _ in (seq 1 (math "$timeout * 2"))
        if curl -fsS -o /dev/null "$url" 2>/dev/null
            return 0
        end
        if not systemctl --user is-active --quiet opencode.service
            echo "oc: service exited during startup:" >&2
            journalctl --user -u opencode.service -n 20 --no-pager >&2
            return 1
        end
        sleep 0.5
    end

    echo "oc: service did not become ready at $url" >&2
    journalctl --user -u opencode.service -n 20 --no-pager >&2
    return 1
end

function oc --description "Manage the OpenCode server (systemd user service)"
    set -l service opencode.service
    set -l secret_file $HOME/.ssh/secrets/opencode.env
    set -l host 0.0.0.0
    set -l port 4096
    set -l local_url "http://127.0.0.1:$port"

    set -l cmd start
    if test (count $argv) -gt 0
        set cmd $argv[1]
        set -e argv[1]
    end

    switch $cmd
        case start
            __oc_password >/dev/null; or return 1

            if systemctl --user is-active --quiet $service
                echo (set_color green)"✔ oc already running"(set_color normal)
            else
                if not systemctl --user start $service
                    echo "oc: failed to start $service" >&2
                    journalctl --user -u $service -n 20 --no-pager >&2
                    return 1
                end
                __oc_wait_ready $local_url 30; or return 1
                echo (set_color green)"✔ oc started"(set_color normal)
            end

            set -l lan_ip (ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}')
            set -l url $local_url
            if test -n "$lan_ip"
                set url "http://$lan_ip:$port"
            end

            echo "   URL:      $url"
            echo "   Local:    $local_url"
            echo "   Logs:     journalctl --user -fu $service"
            echo "   Password: oc password  (stored in $secret_file)"
            echo (set_color yellow)"   Note: bound to $host, reachable from your LAN."(set_color normal)

        case stop
            if not systemctl --user is-active --quiet $service
                echo "oc: not running"
                return 0
            end
            systemctl --user stop $service
            echo "oc: stopped"

        case restart
            __oc_password >/dev/null; or return 1
            if not systemctl --user restart $service
                echo "oc: failed to restart $service" >&2
                journalctl --user -u $service -n 20 --no-pager >&2
                return 1
            end
            __oc_wait_ready $local_url 30; or return 1
            echo (set_color green)"✔ oc restarted"(set_color normal)
            echo "   Local:    $local_url"

        case status
            if systemctl --user is-active --quiet $service
                set -l pid (systemctl --user show -p MainPID --value $service)
                echo (set_color green)"● oc is running"(set_color normal)" (pid $pid, port $port)"
            else
                echo (set_color red)"○ oc is not running"(set_color normal)
                systemctl --user status $service --no-pager -n 0 2>/dev/null
                return 1
            end
            echo "   Local:    $local_url"
            echo "   Logs:     journalctl --user -fu $service"
            if test -f "$secret_file"
                echo "   Secret: $secret_file ("(stat -c '%a' "$secret_file" 2>/dev/null)")"
            else
                echo (set_color yellow)"   Secret file missing: $secret_file"(set_color normal)
            end

        case attach logs
            journalctl --user -fu $service

        case password
            __oc_password

        case help --help -h
            echo "Usage: oc [command]"
            echo
            echo "  start      Start the service and wait until ready (default)"
            echo "  stop       Stop the service"
            echo "  restart    Restart the service"
            echo "  status     Show service state"
            echo "  attach     Follow live logs (journalctl -f)"
            echo "  password   Print the server password"
            echo
            echo "Service:     $service (systemd --user, no auto-start)"
            echo "Password:    $secret_file"
            echo "Create it manually (mode 600) with:"
            echo "  mkdir -m 700 -p ~/.ssh/secrets"
            echo "  printf 'OPENCODE_PASSWORD=yourpassword\n' > ~/.ssh/secrets/opencode.env"
            echo "  chmod 600 ~/.ssh/secrets/opencode.env"

        case '*'
            echo "oc: unknown command '$cmd' (try: oc help)" >&2
            return 1
    end
end

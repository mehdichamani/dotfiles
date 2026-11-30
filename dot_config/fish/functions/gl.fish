function gl --description 'Clean git log (compact by default, -f/--full for detailed columns)'
    set -l full_mode 0
    set -l log_args
    set -l has_limit 0

    for arg in $argv
        switch $arg
            case -f --full
                set full_mode 1
            case '*'
                set -a log_args $arg
        end
    end

    # Support shorthand `gl 20` as `gl -n 20`
    if test (count $log_args) -ge 1; and string match -qr '^[0-9]+$' -- $log_args[1]
        set log_args -n $log_args[1] $log_args[2..-1]
        set has_limit 1
    else
        for arg in $log_args
            if string match -qr '^(-n|--max-count|--all)' -- $arg
                set has_limit 1
                break
            end
        end
    end

    if test $has_limit -eq 0
        set log_args -n 10 $log_args
    end

    set -l fmt '%C(green)%<(13,trunc)%cr%Creset  %s%C(auto)%d%Creset'
    if test $full_mode -eq 1
        set fmt '%C(yellow)%h%Creset  %C(green)%<(13,trunc)%cr%Creset  %C(bold blue)%<(13,trunc)%an%Creset  %s%C(auto)%d%Creset'
    end

    git log \
        --graph \
        --decorate-refs-exclude='refs/remotes/*/HEAD' \
        --pretty=format:$fmt \
        $log_args
end

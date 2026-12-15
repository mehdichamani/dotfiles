# subx - extract a soft text subtitle from a remote MKV (thin wrapper around subx.py)
function subx --description 'Extract a soft text subtitle from a remote MKV via HTTP Range'
    python3 $HOME/.config/scripts/subx.py $argv
end

complete -c subx -f
complete -c subx -s h -l help -d "Show help and usage"
complete -c subx -s c -l check -d "Probe the link (redirect, Range support, size) and exit"
complete -c subx -s l -l list -d "List soft text subtitle tracks and exit"
complete -c subx -s t -l track -x -d "Force subtitle TrackNumber (see --list)"
complete -c subx -s o -l output -r -F -d "Output .srt path ('-' for stdout)"
complete -c subx -l timeout -x -d "Per-request timeout in seconds"
complete -c subx -l retries -x -d "Attempts per range request"
complete -c subx -l version -d "Print version"

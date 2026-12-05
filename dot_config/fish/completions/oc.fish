# Completions for oc (OpenCode server lifecycle)
complete -c oc -f
complete -c oc -n '__fish_is_first_arg' -a start -d 'Start the server detached'
complete -c oc -n '__fish_is_first_arg' -a stop -d 'Stop the server'
complete -c oc -n '__fish_is_first_arg' -a restart -d 'Restart the server'
complete -c oc -n '__fish_is_first_arg' -a status -d 'Show session state'
complete -c oc -n '__fish_is_first_arg' -a attach -d 'Attach to the tmux session'
complete -c oc -n '__fish_is_first_arg' -a password -d 'Print the server password'
complete -c oc -n '__fish_is_first_arg' -a help -d 'Show usage'

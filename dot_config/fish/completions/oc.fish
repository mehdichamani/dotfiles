# Completions for oc (OpenCode systemd user service)
complete -c oc -f
complete -c oc -n '__fish_is_first_arg' -a start -d 'Start the service and wait until ready'
complete -c oc -n '__fish_is_first_arg' -a stop -d 'Stop the service'
complete -c oc -n '__fish_is_first_arg' -a restart -d 'Restart the service'
complete -c oc -n '__fish_is_first_arg' -a status -d 'Show service state'
complete -c oc -n '__fish_is_first_arg' -a attach -d 'Follow live logs (journalctl -f)'
complete -c oc -n '__fish_is_first_arg' -a logs -d 'Follow live logs (journalctl -f)'
complete -c oc -n '__fish_is_first_arg' -a password -d 'Print the server password'
complete -c oc -n '__fish_is_first_arg' -a help -d 'Show usage'

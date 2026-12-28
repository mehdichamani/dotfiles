# Completions for tdns
complete -c tdns -f
complete -c tdns -n '__fish_is_first_token' -a list   -d "List providers and current state"
complete -c tdns -n '__fish_is_first_token' -a set    -d "Set Private DNS to a provider"
complete -c tdns -n '__fish_is_first_token' -a off    -d "Turn Private DNS off"
complete -c tdns -n '__fish_is_first_token' -a next   -d "Switch to the next provider in order"
complete -c tdns -n '__fish_is_first_token' -a status -d "Show device settings and saved state"

# Provider names come live from the vault TOML (never hardcoded here).
complete -c tdns -n '__fish_seen_subcommand_from set' \
    -a '(python3 $HOME/.config/scripts/tdns aliases 2>/dev/null)' -d "Provider name"

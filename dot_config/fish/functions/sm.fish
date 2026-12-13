# sm — SSH & Secrets Vault Manager (thin wrapper around sm.py)
function sm --description 'Unified SSH & Secrets Vault Manager'
    python3 $HOME/.config/scripts/sm.py $argv
end

# Auto-completions for sm
complete -c sm -f
complete -c sm -s h -l help -d "Show help message"
complete -c sm -n '__fish_is_first_token' -a sync    -d "P2P Mesh sync with peer devices"
complete -c sm -n '__fish_is_first_token' -a push    -d "Push and encrypt local vault to Cloud"
complete -c sm -n '__fish_is_first_token' -a send    -d "Alias for push"
complete -c sm -n '__fish_is_first_token' -a pull    -d "Pull and decrypt Cloud vault to local"
complete -c sm -n '__fish_is_first_token' -a get     -d "Alias for pull"
complete -c sm -n '__fish_is_first_token' -a status  -d "Check local status against cloud"
complete -c sm -n '__fish_is_first_token' -a history -d "List cloud snapshot versions"
complete -c sm -n '__fish_is_first_token' -a rekey   -d "Re-encrypt with a new passphrase"
complete -c sm -n '__fish_is_first_token' -a purge   -d "Delete historical snapshots"
complete -c sm -n '__fish_is_first_token' -a backup  -d "List local backups"
complete -c sm -n '__fish_is_first_token' -a restore -d "Restore a local backup"
complete -c sm -n '__fish_is_first_token' -a undo    -d "Undo the last write"
complete -c sm -n '__fish_is_first_token' -a doctor  -d "Check dependencies and paths"
complete -c sm -n '__fish_seen_subcommand_from pull get' -l prune -d "Delete local files missing from the snapshot"

# Flags
complete -c sm -n '__fish_seen_subcommand_from sync pull get' -s n -l dry-run -d "Preview changes without applying"
complete -c sm -n '__fish_seen_subcommand_from sync' -s m -l mirror -d "Push and mirror (delete extra files on peer)"
complete -c sm -n '__fish_seen_subcommand_from sync' -l allow-remote -d "Allow writing to peer in sandbox mode"
complete -c sm -n '__fish_seen_subcommand_from pull get' -s v -l version -d "Cloud snapshot version number (1 to 5)"
complete -c sm -n '__fish_seen_subcommand_from pull get sync' -s d -l diff -d "Show line diff"
complete -c sm -n '__fish_seen_subcommand_from pull get' -s y -l yes -d "Apply changes without confirmation"

# Targets completion for sync
complete -c sm -n '__fish_seen_subcommand_from sync' -a '(python3 ~/.config/scripts/mesh_core.py complete 2>/dev/null)' -d "Peer Node"

# tdns — manage Android Private DNS (DoT) candidates from the sm vault.
# Thin wrapper around ~/.config/scripts/tdns (python): runs the command
# and syncs the saved state into the current fish session for the prompt.
function tdns --description "Manage Android Private DNS (DoT) from the sm vault"
    python3 "$HOME/.config/scripts/tdns" $argv
    set -l rc $status

    # Sync dot_state to the prompt (like px syncs http_proxy).
    if test -s "$HOME/.config/dot_state"
        set -l val (string trim < "$HOME/.config/dot_state" 2>/dev/null)
        if test -n "$val"
            set -gx dot_state "$val"
        else
            set -e dot_state
        end
    else
        set -e dot_state
    end
    return $rc
end

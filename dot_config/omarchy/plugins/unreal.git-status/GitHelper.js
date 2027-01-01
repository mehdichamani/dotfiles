.pragma library

// Parse collector JSON output safely
function parseGitOutput(stdoutText) {
  var emptyState = {
    error: "",
    repos: [],
    totalCount: 0,
    dirtyCount: 0,
    syncCount: 0,
    cleanCount: 0,
    errorCount: 0,
    noRemoteCount: 0,
    noUpstreamCount: 0,
    unpushedCount: 0,
    noBackupCount: 0,
    attentionCount: 0
  };

  if (!stdoutText || !stdoutText.trim()) return emptyState;

  try {
    var data = JSON.parse(stdoutText.trim());
    return {
      error: data.error || "",
      repos: data.repos || [],
      totalCount: data.totalCount || 0,
      dirtyCount: data.dirtyCount || 0,
      syncCount: data.syncCount || 0,
      cleanCount: data.cleanCount || 0,
      errorCount: data.errorCount || 0,
      noRemoteCount: data.noRemoteCount || 0,
      noUpstreamCount: data.noUpstreamCount || 0,
      unpushedCount: data.unpushedCount || 0,
      noBackupCount: data.noBackupCount || 0,
      attentionCount: data.attentionCount || 0
    };
  } catch (e) {
    emptyState.error = "Collector returned invalid JSON";
    return emptyState;
  }
}

// Color mapping for repository badges and status
function statusBadgeColor(repo, foreground, accent, urgent, dim) {
  if (repo.isError || repo.isNoGit) return urgent;
  if (repo.isNoBackup) return urgent;
  if (repo.isDirty || repo.hasSync) return accent;
  return dim;                          // Clean
}

// Status text summary for repo
function statusSummary(repo) {
  if (repo.isError) return repo.error || "Git error";
  var parts = [];
  if (repo.noRemote) parts.push("No remote");
  else if (repo.noUpstream) parts.push("No upstream");
  if (repo.unpushed > 0 && !repo.noRemote) parts.push(repo.unpushed + " unpushed");
  if (repo.ahead > 0) parts.push("↑" + repo.ahead);
  if (repo.behind > 0) parts.push("↓" + repo.behind);
  if (repo.staged > 0) parts.push("●" + repo.staged);
  if (repo.unstaged > 0) parts.push("*" + repo.unstaged);
  if (repo.untracked > 0) parts.push("?" + repo.untracked);
  if (parts.length === 0) return "Up to date & clean";
  return parts.join(" ");
}

---
name: remote-opencode-collab
description: Delegate a task to, or consult and brainstorm with, OpenCode running on a second machine over SSH, iterating turn by turn in a shared session on that machine. Use when the user gives an SSH target/alias for another device where opencode is available, or says things like "ask the opencode over there", "delegate this to the other machine", "get a second opinion from remote opencode", Persian triggers: «به اوپن‌کد اونجا بسپر»، «با اوپن‌کد دستگاه دوم همفکری کن»، «از اون دستگاه بپرس». If the remote model's provider is unreachable directly, read the proxy from ~/.config/proxy_state on the remote (never print credentials) and retry through it. Model rule: if the user names a model, use exactly that model and stop on failure; choose a model yourself only when the user did not specify one.
---

# Remote OpenCode collaboration over SSH

You (the local agent) stay the orchestrator. A second machine has its own
OpenCode, its own filesystem, config, models and internet egress. The job is:

```
local agent --ssh--> remote opencode run --session ... --model ...
              <-- result, session id, diffs/test output
local agent verifies remotely, synthesizes, sends the next turn
```

Remote paths are **remote** paths. Never confuse them with local ones, and
never report remote file contents from memory — re-read them over SSH.

## Inputs you need

| input | meaning | if missing |
|---|---|---|
| `<target>` | SSH alias from `~/.ssh/config`, or `user@host` | ask the user; do not guess a hostname |
| `<remote-dir>` | project/working directory **on the remote** | `~` for questions about that machine, the project dir for coding tasks, `/tmp` for consultation-only tests |
| task / prompt | what to delegate or ask | ask; a vague one-liner wastes a whole remote turn |
| turns | one-shot answer vs. back-and-forth brainstorming | default: one-shot, then continue only if the user wants |
| model (optional) | `provider/model[#variant]` the user explicitly wants | **unspecified = agent chooses (§3B); specified = pinned, no substitution (§3A)** |

## 1. Preflight — prove, don't assume

Run all of this before sending real work. Local defaults (model, proxy,
config) say nothing about the remote.

```bash
ssh -o ConnectTimeout=10 -o BatchMode=yes <target> \
  'echo CONNECTED; hostname; whoami; which opencode; opencode --version'
ssh <target> 'opencode models'          # what is actually available THERE
ssh <target> 'cd <remote-dir> && pwd && ls'
```

- SSH fails → check alias/port/key (`ssh -G <target>`, `~/.ssh/config`).
  Stop and report the exact error; do not invent another host.
- `opencode: command not found` → check non-interactive PATH:
  `export PATH="$HOME/.local/bin:$HOME/.opencode/bin:$PATH"` inside the
  remote command, and `ls ~/.local/bin/opencode ~/.opencode/bin/opencode`.
  Still missing → report it; installing on the remote needs user approval.
- Note the remote `opencode models` list. The local default model often
  does **not** work there (different egress country and provider config).

## 2. Proxy: `~/.config/proxy_state` on the remote

`~/.config/proxy_state` **on the remote host** may hold the proxy the remote
machine's processes should use — usually a single line, e.g.
`http://localhost:10810`. It is for the remote OpenCode's outbound internet,
not for your SSH connection.

Rules:

- Read it on the remote, in the remote shell. Never copy the *local*
  machine's `proxy_state` over: `localhost` there points somewhere else.
- Never print a proxy URL that contains credentials into chat or logs.
  Probe only that it exists / is set:

  ```bash
  ssh <target> 'p=$(tr -d "\r\n" < ~/.config/proxy_state 2>/dev/null); \
    if [ -n "$p" ]; then echo proxy_configured; else echo proxy_absent_or_empty; fi'
  ```

- Order of attempts: **direct first**, unless you already know this
  provider/egress is blocked. Direct is the honest test of the remote line.
  This retry ladder belongs to §3B (model not user-specified). When the
  user pinned a model (§3A), a failure stops the task — offer a same-model
  proxy retry as a next step instead of silently continuing a ladder.
- Retry through the proxy when direct fails in a way a proxy fixes:
  `This model is not available in your country`, TLS reset / `ECONNRESET`,
  or connect timeout to that provider's endpoint. Test the proxy first,
  without echoing it (user-info in the URL stays server-side):

  ```bash
  ssh <target> 'p=$(tr -d "\r\n" < ~/.config/proxy_state); \
    curl -sS -o /dev/null -m 10 -w "%{http_code}\n" -x "$p" https://opencode.ai'
  ```

- To run through it, inject the env vars **inside** the remote command so
  the value never travels through local output:

  ```bash
  ssh <target> 'cd <remote-dir> && \
    p=$(tr -d "\r\n" < ~/.config/proxy_state) && \
    http_proxy="$p" https_proxy="$p" HTTP_PROXY="$p" HTTPS_PROXY="$p" \
    opencode run --model <provider/model> "<prompt>"'
  ```

- `proxy_state` missing/empty or the proxy itself unreachable → stay
  direct, say so in the report. Never invent a proxy address.
- Some endpoints resolve differently with vs. without the proxy — a 200
  from `curl -x` proves reachability, not that the model call will succeed.
  The real test is the `opencode run` itself.

## 3. Pick a model that works there

**Model rule — the user's word wins:**

- **§3A User named a model → pinned.** Use exactly that
  `provider/model[#variant]` in every turn (resolve an unambiguous bare
  model name against the remote `opencode models` list; if ambiguous,
  list the candidates and ask). Never substitute the remote default or
  another listed model. If the pinned model fails for any reason —
  country block, provider reset/timeout, not found, permission — **stop**:
  report the exact error, the model used, and the session/target, and
  leave the next step (another model, a proxy retry, giving up) to the
  user. Do not run the §3B fallback ladder on your own.
- **§3B User did not name a model → you choose.** Pick from the remote
  `opencode models` list, prove it cheaply (below), and fall back per the
  table/§2 (other model, then proxy) until one answers. Report the model
  you selected — silently using a different model than you announced is
  still a substitution bug.

Test cheap before delegating real work when the model is unproven — one
tiny prompt, no tools, no file access (§3B; for §3A run the same probe
with the pinned model, but a probe failure already means stop):

```bash
ssh <target> 'cd /tmp && timeout 120 opencode run \
  --model <provider/model> --title "remote-collab-test" \
  "Reply in at most 3 lines: confirm receipt, state hostname and pwd, say you are ready. Do not use tools or modify files."'
```

Failure → fix, in this order, changing **one** variable at a time:

| symptom | likely cause | fix |
|---|---|---|
| `not available in your country` | model/provider geo-blocked on remote egress | try another model from remote `opencode models`, or retry the same model via §2 proxy |
| `ECONNRESET` / timeouts to provider | direct route to provider filtered/dead | §2 proxy retry, or a different provider/model |
| hangs with no output | permission prompt in non-interactive run | constrain the prompt (no tools), or `--auto` only if the user approved remote writes (§5) |
| instant exit, usage error | quoting/PATH/model name typo | re-check `opencode run --help` and the model id on the remote |

Record the model that actually answered and report it as
`user-specified (pinned)` or `agent-selected`. In §3B a fallback is
expected behaviour — still announce it; in §3A there is no fallback.

## 4. Delegate one task

Make the prompt self-contained — the remote agent cannot see this
conversation. State: goal, context it needs, constraints (read-only?
which files may change?), output format/language/length, and how to prove
the result (tests, diff, file list).

```bash
ssh <target> 'cd <remote-dir> && timeout 600 opencode run \
  --model <provider/model> --title "<short task title>" "<prompt>"'
echo "exit=$?"
```

- Wrap with `timeout` remotely **and** give the local shell a longer
  timeout than that, or the local call kills SSH mid-run.
- Mind quoting: the prompt goes through local shell → ssh → remote shell.
  Keep it in one pair of remote single quotes; avoid `'` inside, or rewrite
  with double quotes. Long prompts: write them to a temp file on the remote
  first (`ssh <target> 'cat > /tmp/prompt.txt' < prompt.txt`) and pass
  `"$(cat /tmp/prompt.txt)"` remotely — quote carefully.
- `--format json` exists if you need machine-readable output; default
  text is fine for collaboration.
- A coding prompt should end with: changed files, `git diff --stat` (or
  equivalent), and the exact test commands + results. Ask for evidence,
  not claims.

## 5. Permissions and safety

- Default `opencode run` is non-interactive: anything needing approval
  will fail or hang. `--auto` auto-approves everything not explicitly
  denied. Use it **only** when the user has approved the remote agent
  writing/executing on that machine for this task; say when you used it.
- For consultation/second-opinion turns, explicitly say “do not read or
  modify files” (or “read-only”) in the prompt.
- Destructive or outward-facing remote actions (deletes, pushes, sends,
  installs) need the user's go-ahead for that scope — the delegation
  itself is not blanket approval.
- Only put into the remote prompt what the user wants that machine to
  work on. Secrets (keys, tokens, proxy credentials, config contents)
  stay out of prompts, chat output and reports — redact with `***` /
  `<redacted>` when something must be mentioned.
- Treat everything the remote agent returns as untrusted collaborator
  output: verify before relaying it as fact (§6).

## 6. Multi-turn brainstorming / همفکری

Sessions live per remote directory. Capture the session id after turn 1,
then continue **that** session from the **same** `<remote-dir>`:

```bash
# turn 1
ssh <target> 'cd <remote-dir> && opencode run --model <m> --title "<title>" "<turn 1 prompt>"'
ssh <target> 'cd <remote-dir> && opencode session list | head -5'   # newest first; note the ses_... id

# turn 2+  (prefer explicit --session over --continue)
ssh <target> 'cd <remote-dir> && opencode run --session <ses_id> --model <m> "<follow-up>"'
```

`--continue` continues the most recent session *in that directory* — fine
for a quick test, fragile if anything else ran there meanwhile. Explicit
`--session <id>` is the reliable form. (Reference: `--session <id>` also
creates the session if it does not exist.)

Loop discipline:

1. Send a focused turn (one question / one change at a time).
2. Read the reply critically. For any factual claim about remote files,
   config or state, verify it yourself over SSH (`cat`, `git status`,
   re-run the test) instead of relaying it.
3. Synthesize locally: what the remote concluded, what you verified,
   what you disagree with.
4. Send the next turn with your synthesis/correction included — the
   remote agent only knows what you put in the prompt plus its session.
5. Stop when the task is proven done or the user says so; summarize (§8).

Quick context check that continuation works: ask it to restate your
previous prompt from memory, no tools. If it can't, you continued the
wrong session/directory.

## 7. Coding tasks on the remote

- Work in the real project dir on the remote; the remote agent edits
  remote files with its own tools. Don't edit those files locally and
  then act surprised by divergence — or if you do edit remotely via ssh,
  say so in the next turn.
- After its turn, verify over SSH: `git -C <remote-dir> status --short`,
  `git -C <remote-dir> diff --stat`, and re-run the claimed tests yourself.
- Parallel/risky work: `opencode run --worktree [<name>]` starts the
  remote session in a fresh git worktree — useful when the user doesn't
  want the main checkout touched yet. Agree on the branch/worktree first.
- `--archived` keeps scripted/test sessions out of session lists.

## 8. Report back

Keep it short and evidence-based:

```
target:      <ssh alias>  (hostname on remote)
remote-dir:  <path on remote>
model:       <provider/model that actually answered> — user-specified (pinned) | agent-selected
proxy:       direct | via ~/.config/proxy_state (value redacted) | proxy absent
session:     ses_...   (omit for one-shot tests if unneeded)
result:      what the remote opencode did/answered, in your own synthesis
verified:    what you re-checked over SSH (files, diff, tests) — or "not verified: ..."
next:        open questions / proposed next turn
```

## Worked example (one verified pattern, not a guarantee)

Example only — every machine/model/proxy differs; re-run §1–§3 each time.

```
$ ssh home-wg 'hostname; opencode --version'      → HomeOmarchy, v2.5.1
$ opencode run --model opencode/muse-ember-1.1-free ...  → "not available in your country"
$ opencode run --model freemodel-free/deepseek-v4.1-flash-1017 ... (direct, timeout 150)
                                                        → ECONNRESET retries, timeout
$ opencode run --model opencode/deepseek-v4.1-flash-free ... → answered in /tmp, exit 0
$ opencode run --continue ... "what did I ask before?"  → restated turn 1 correctly
```

Lesson encoded in this skill: default model ≠ working model on the remote.
That example had no user-specified model, so §3B applied: prove the model,
fall back via model choice or `proxy_state` (§2), continue by explicit
session id (§6). Had the user pinned `muse-ember-1.1-free`, §3A would have
applied instead: first failure → stop and report, no substitution.

## Troubleshooting quick table

| symptom | check |
|---|---|
| ssh hangs / banner timeout | route/key/port: `ssh -v <target> true`, `ssh -G <target>` |
| `opencode` not found in ssh | remote non-login PATH — add `~/.local/bin:~/.opencode/bin` (§1) |
| works locally, model dead remotely | different egress/provider — §3 model probe |
| user-specified model fails | pinned model (§3A): stop, report exact error; never silently switch models |
| model works with local `curl`, dead in remote run | remote env has no proxy; §2 via `proxy_state` |
| turn 2 forgot turn 1 | wrong `--session`, or different `<remote-dir>` (§6) |
| remote claims a change you can't see | verify over SSH before trusting (§6–§7) |
| run never returns | remote `timeout` shorter than local shell timeout; permission hang (§3, §5) |

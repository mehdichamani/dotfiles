---
name: browser-headed
description: Open a real, visible Chromium window with playwright-cli so the user and the agent share the same page. Use whenever the user asks to open a site, review or debug a page, click through a UI, or says "both of us work on it". Complements the built-in Browser skill (in-app) and the playwright-cli skill (command reference).
allowed-tools: Bash(playwright-cli:*) Bash(opencode pair:*) Bash(ss:*)
---

# Headed browser for shared work

`playwright-cli` drives a real Chromium. This skill fixes the one thing it gets wrong by default:
it opens **headless**, which the user can neither see nor touch.

## The rule

- **Always open `--headed`.** Every time this skill is used, a visible window appears on the user's
  desktop, and both of you can work in it.
- **Only exception:** *you* need to check something for yourself (verify a page renders, scrape text,
  follow a repro) and the user did **not** ask for a browser. Then headless is fine — faster and it
  leaves no window behind.
- **Never** fake a visible browser with screenshots when the user wants to interact.
- Close a headed browser you opened when the work is done. **Never** close one the user is still
  using.

## Basics

```bash
# open a shared, visible window (do not forget --headed)
playwright-cli open https://example.com --headed

# agent-only check, nobody needs to see it
playwright-cli open https://example.com

playwright-cli snapshot                  # accessibility tree with refs (e1, e2, ...)
playwright-cli click e15
playwright-cli fill e5 "text" --submit
playwright-cli press Enter
playwright-cli --raw eval "location.href"
playwright-cli screenshot --filename=/tmp/opencode/page.png
playwright-cli close
```

Sessions are scoped to the **current working directory**: run every command from the directory you
opened the browser in. From elsewhere `playwright-cli list` reports "(no browsers)" while the window
is still alive. Prefer `/tmp/opencode` as that directory.

Headed sessions never idle out (headless ones expire after an hour), so cleanup is your job.

## Connecting to a local OpenCode server

The OpenCode web UI (`http://127.0.0.1:<port>/`) shows "Connect to a server" and `401`s on
`/api/info` until the browser is paired. A bare `opencode pair` may print a port that belongs to a
different server instance, so pin the URL to the port that is actually serving the app:

```bash
ss -ltnp | grep opencode                                   # find the real listener

opencode pair --url http://127.0.0.1:4096                    # one-time link, dies in 5 minutes

playwright-cli open "http://127.0.0.1:4096/auth/connect/<token>" --headed
```

A `401` on the raw `/auth/connect/<token>` document is usually harmless — the CLI reports that one
response while the page has already stored the credential and redirected. Confirm instead:

```bash
playwright-cli --raw eval "location.href"   # expect .../server/<encoded-origin>/session/ses_...
```

Still on "Connect to a server"? The token was dead or belonged to another instance — mint a fresh
link. `--remote` exposes the server to the internet: only with explicit permission.

## Delegating to the full reference

This skill is about *how we open the browser*. For the complete command surface (tabs, storage,
routes, tracing, video, annotate/dashboard, WebMCP, tests) use the `playwright-cli` skill that ships
with the package. It is the command reference; this file is the policy.

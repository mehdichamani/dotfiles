import { spawn } from "node:child_process"
import { Plugin } from "@opencode/plugin"

const SOUNDS = {
  done: "/home/unreal/.gemini/config/hooks/sounds/done.wav",
  error: "/home/unreal/.gemini/config/hooks/sounds/error.wav",
  question: "/home/unreal/.gemini/config/hooks/sounds/question.wav",
} as const

const VOLUME = "0.4"

const IGNORED_ERRORS = new Set([
  "provider.free-limit",
  "provider.go-limit",
  "provider.go-access",
])

// OpenCode creates one plugin instance per loaded location, but every instance
// subscribes to the same server-wide event stream. Deduplicate by event ID so
// a single event only plays one sound per server process.
const STATE_KEY = Symbol.for("unreal.antigravity-sounds.seen")

function alreadyHandled(event: any): boolean {
  const id = event?.id
  if (!id) return false
  const g = globalThis as any
  const state: Map<string, number> = (g[STATE_KEY] ??= new Map())
  const now = Date.now()
  for (const [key, at] of state) {
    if (now - at > 60_000) state.delete(key)
  }
  if (state.has(id)) return true
  state.set(id, now)
  return false
}

function play(name: keyof typeof SOUNDS) {
  try {
    const child = spawn("/usr/bin/pw-play", [`--volume=${VOLUME}`, SOUNDS[name]], {
      stdio: "ignore",
      detached: true,
    })
    child.on("error", () => {})
    child.unref()
  } catch {
    // Never let audio failures break OpenCode.
  }
}

export default Plugin.define({
  id: "unreal.antigravity-sounds",
  async setup(ctx) {
    const controller = new AbortController()
    const forms = new Set<string>()
    const permissions = new Set<string>()

    const handle = async (event: any) => {
      if (alreadyHandled(event)) return

      switch (event.type) {
        case "form.created": {
          const id = event.data?.form?.id
          if (id) {
            if (forms.has(id)) return
            forms.add(id)
          }
          play("question")
          return
        }
        case "form.replied":
        case "form.cancelled": {
          const id = event.data?.id ?? event.data?.form?.id
          if (id) forms.delete(id)
          return
        }
        case "permission.asked": {
          const id = event.data?.id
          if (id) {
            if (permissions.has(id)) return
            permissions.add(id)
          }
          play("question")
          return
        }
        case "permission.replied": {
          const id = event.data?.requestID ?? event.data?.id
          if (id) permissions.delete(id)
          return
        }
        case "session.execution.succeeded": {
          const sessionID = event.data?.sessionID
          if (!sessionID) return
          const session = await ctx.session.get({ sessionID }).catch(() => undefined)
          if (session?.parentID) return
          play("done")
          return
        }
        case "session.execution.failed": {
          if (IGNORED_ERRORS.has(event.data?.error?.type)) return
          play("error")
          return
        }
      }
    }

    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({ signal: controller.signal })) {
          await handle(event).catch(() => {})
        }
      } catch {
        // Subscription aborted during plugin unload.
      }
    })()

    return () => controller.abort()
  },
})

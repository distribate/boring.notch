import { Plugin } from "@opencode/plugin"
import { existsSync } from "node:fs"
import { hostname } from "node:os"

/**
 * OpenCode → Boring Notch bridge.
 *
 * Pushes session lifecycle events to the notch AI Agents widget via the `notch` CLI.
 * Install: copy this folder to ~/.config/opencode/plugins/notch-bridge/
 * Requires the CLI at ~/.local/bin/notch (or set NOTCH_CLI).
 */

const HOME = process.env.HOME ?? ""
const NOTCH = process.env.NOTCH_CLI ?? `${HOME}/.local/bin/notch`
const AGENT_HOST =
  process.env.NOTCH_AGENT_HOST ?? (process.platform === "darwin" ? "mac" : hostname())

type AnyRecord = Record<string, any>

function textMessage(raw: unknown): string | null {
  if (typeof raw !== "string") return null
  const clean = raw.replace(/\s+/g, " ").trim()
  if (!clean) return null
  return clean.length > 160 ? `${clean.slice(0, 157)}…` : clean
}

function sessionIDOf(data: AnyRecord): string | undefined {
  const candidate =
    data.sessionID ??
    data.sessionId ??
    data.request?.sessionID ??
    data.permission?.sessionID ??
    data.item?.sessionID ??
    (typeof data.id === "string" && data.id.startsWith("ses") ? data.id : undefined)
  return typeof candidate === "string" && candidate.length > 0 ? candidate : undefined
}

async function callNotch(args: string[]): Promise<void> {
  try {
    if (!existsSync(NOTCH)) return
    const proc = Bun.spawn([NOTCH, ...args], { stdout: "ignore", stderr: "ignore" })
    await proc.exited
  } catch {
    /* CLI unavailable — never break OpenCode */
  }
}

export default Plugin.define({
  id: "notch-bridge",
  async setup(ctx) {
    const controller = new AbortController()

    void (async () => {
      for await (const event of ctx.event.subscribe({
        types: [
          "session.execution.started",
          "session.text.ended",
          "session.idle",
          "session.execution.failed",
          "session.execution.interrupted",
          "session.deleted",
          "permission.asked",
          "permission.replied",
        ],
        signal: controller.signal,
      })) {
        try {
          const data: AnyRecord = (event.data ?? {}) as AnyRecord
          const sid = sessionIDOf(data)
          if (!sid) continue

          if (event.type === "session.execution.started") {
            const title =
              (typeof data.title === "string" && data.title) ||
              (typeof data.session?.title === "string" && data.session.title) ||
              `OpenCode ${sid.slice(-6)}`
            const project =
              (typeof data.cwd === "string" && data.cwd) ||
              (typeof data.directory === "string" && data.directory) ||
              process.cwd()
            const model =
              (typeof data.model === "string" && data.model) ||
              (typeof data.modelID === "string" && data.modelID) ||
              undefined
            const args = [
              "agent", "start", sid,
              "--title", String(title),
              "--project", String(project),
              "--agent", "opencode",
              "--host", AGENT_HOST,
              "--state", "working",
              "--focus-path", String(project),
            ]
            if (model) args.push("--model", String(model))
            await callNotch(args)
            continue
          }

          if (event.type === "session.text.ended") {
            const msg = textMessage(data.text)
            if (msg) {
              await callNotch([
                "agent", "state", sid, "--state", "working", "--message", msg, "--host", AGENT_HOST,
              ])
            }
            continue
          }

          if (event.type === "permission.asked") {
            const what =
              textMessage(data.title ?? data.message ?? data.action ?? data.permission ?? "Permission requested") ??
              "Permission requested"
            await callNotch([
              "agent", "state", sid, "--state", "waiting_permission", "--message", what, "--host", AGENT_HOST,
            ])
            continue
          }

          if (event.type === "permission.replied") {
            await callNotch([
              "agent", "state", sid, "--state", "working", "--message", "Permission answered", "--host", AGENT_HOST,
            ])
            continue
          }

          if (event.type === "session.idle") {
            await callNotch(["agent", "state", sid, "--state", "done", "--host", AGENT_HOST])
            continue
          }

          if (event.type === "session.execution.failed") {
            const msg = textMessage(data.error?.message ?? data.message ?? data.error ?? "Execution failed")
            const args = ["agent", "end", sid, "--state", "error", "--host", AGENT_HOST]
            if (msg) args.push("--message", msg)
            await callNotch(args)
            continue
          }

          if (event.type === "session.execution.interrupted") {
            await callNotch(["agent", "end", sid, "--state", "cancelled", "--host", AGENT_HOST])
            continue
          }

          if (event.type === "session.deleted") {
            await callNotch(["agent", "remove", sid])
            continue
          }
        } catch {
          /* ignore event errors */
        }
      }
    })()
  },
})

import fs from "node:fs/promises"
import { fileURLToPath } from "node:url"

const PLUGIN_ID = "unbound.chrome"
const SKILL_ID = "unbound.chrome-bridge"
const SKILL_PATH = fileURLToPath(new URL("./skills/chrome-bridge/SKILL.md", import.meta.url))

const connectedMacsOutput = {
  type: "object",
  required: ["pluginID", "opencodeVersion", "macs"],
  additionalProperties: false,
  properties: {
    pluginID: { type: "string" },
    opencodeVersion: { type: "string" },
    macs: {
      type: "array",
      items: {
        type: "object",
        required: ["namespace", "tools"],
        additionalProperties: false,
        properties: {
          namespace: { type: "string" },
          tools: { type: "array", items: { type: "string" } },
        },
      },
    },
  },
}

const rpcDefinition = {
  id: PLUGIN_ID,
  methods: {
    connectedMacs: {
      input: { type: "object", additionalProperties: false },
      output: connectedMacsOutput,
    },
  },
  events: {},
}

export default {
  id: PLUGIN_ID,
  async setup(ctx) {
    const skillBody = await fs.readFile(SKILL_PATH, "utf8")

    await ctx.skill.transform((editor) => {
      editor.add({
        id: SKILL_ID,
        name: "chrome-bridge",
        description: "Operate shared or allowed Google Chrome tabs on paired Macs via Unbound's native OpenCode client-MCP bridge.",
        autoinvoke: false,
        path: SKILL_PATH,
        content: skillBody,
      })
    })

    await ctx.rpc.register(rpcDefinition, {
      connectedMacs: async () => {
        const tools = await ctx.tool.list()
        const byNamespace = new Map()
        for (const tool of tools) {
          const ns = tool.options?.namespace
          if (typeof ns !== "string" || !ns.startsWith("chrome_")) continue
          if (!byNamespace.has(ns)) byNamespace.set(ns, [])
          byNamespace.get(ns).push(tool.name)
        }
        const macs = Array.from(byNamespace.entries())
          .sort(([a], [b]) => a.localeCompare(b))
          .map(([namespace, names]) => ({
            namespace,
            tools: names.sort((a, b) => a.localeCompare(b)),
          }))
        return {
          pluginID: PLUGIN_ID,
          opencodeVersion: ctx.app?.version ?? "unknown",
          macs,
        }
      },
    })
  },
}

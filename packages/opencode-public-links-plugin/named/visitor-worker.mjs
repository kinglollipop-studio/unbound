import { namedShell } from "./visitor-shell.mjs"
import { namedSandbox, packedPolicy } from "./workspace.mjs"
import { visitorRequest } from "./visitor-router.mjs"

export default {
  fetch(request, env, ctx) {
    return visitorRequest(request, env, ctx, { render: namedShell, sandbox: namedSandbox, packedPolicy })
  },
}

import { rm } from "node:fs/promises"

export function disposeStableAssetsFixture(t, root, dispose) {
  t.after(async () => {
    await dispose()
    if (t.passed && !t.signal.aborted) await rm(root, { recursive: true, force: true })
  })
}

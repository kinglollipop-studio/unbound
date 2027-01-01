// OpenCode loads its own copy of this plugin for every project's folder, so what the copies share can't be in a module
// variable. Nothing here is ever written anywhere. A newer version finds what an older one left: only add to it.
export const shared = (globalThis[Symbol.for("unbound.secret")] ??= {
  // Values to hide, each with its encodings.
  forms: new Map(),
  // Cards waiting for the owner. A restart ends the tool call, so nothing needs to be kept.
  pending: new Map(),
  // Once the service has filled something in, it checks texts for those values too. Undefined until it has said whether it did.
  vaultUsed: undefined,
  filling: 0,
  // Fingerprints of texts the service found nothing in, so a long conversation isn't sent to it again for every request.
  clean: new Set(),
})
// When the last text or mail was sent whose code was used, for each site. An older one is never tried again.
shared.usedTexts ??= new Map()
// Fingerprints of codes being entered or just entered, including identical codes redelivered later.
shared.codeAttempts ??= new Set()
// When the Mac refused a password, whichever conversation asked.
shared.macRefused ??= []

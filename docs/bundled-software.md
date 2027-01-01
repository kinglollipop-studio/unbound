# Bundled software

The source checkout builds an OpenCode client and includes the bundled plugin archives. It does not itself contain the stock OpenCode binary used by **Get started** or Sparkle; the ready-made Mac app built by [the public macOS release route](../deploy/macos/public-release.md) embeds stock OpenCode **2.7.0**, Sparkle **2.11.0** and their license files in the app. Live voice calls are included through the pinned `LiveKitWebRTC` package; its complete third-party notices are in [`apple/UnboundApp/Resources/LiveKitWebRTC-THIRD_PARTY_NOTICES.txt`](../apple/UnboundApp/Resources/LiveKitWebRTC-THIRD_PARTY_NOTICES.txt) and are bundled into the app. To pair a source build or ready-made app with a remote server, use [the first-server guide](first-server-setup.md) with OpenCode **2.7.0** and a private HTTPS address you control; [the manual steps](first-server.md) cover the same setup without the installer. Apple push alerts for a self-built iPhone or iPad app need your own relay and APNs key, described in [Push alerts](push-alerts.md); the Mac app needs no relay.

See [Third-party notices](../THIRD_PARTY_NOTICES.md) for the inventory and terms that accompany the source. Connection and provider icons are from Simple Icons 16.42.0 (CC0 1.0) and LobeHub Icons 1.107.0 (MIT), with per-icon sources and notes in `apple/OpenCodeKit/Sources/OpenCodeKit/Resources/ConnectionMarks.txt`. The Apple plugin catalog pins each archive by version and SHA-256. The source profile includes the corresponding package inputs, including the exact historical source used to reproduce the existing Coordinator 0.1.3 bundle. The newer Role Selector on a server is a separate package; the stock app does not replace it.

Before distributing any source archive, run these checks from its extracted root:

```sh
python3 -IB scripts/check_bundled_sources.py
python3 -IB scripts/check_third_party_notices.py
```

The first command compares every archive member with the included source; the second checks notice coverage and approval. Neither checks a signed app, notarization, device pairing, or notification delivery. Keep the notices with the exact delivered files; review any different build or download separately.

# Guest comments in MobileSafari

This opt-in test drives **Apple MobileSafari**, not a WKWebView or headless WebKit.
Use your own booted iOS 27+ simulator, Xcode, XcodeGen, Node, Python 3 and jq.
The runner never selects, boots, erases or deletes a simulator.

```sh
./run.sh "$UDID" public normal "$SCRATCH_DIR"
./run.sh "$UDID" named normal "$SCRATCH_DIR"
./run.sh "$UDID" public private "$SCRATCH_DIR"
./run.sh "$UDID" named private "$SCRATCH_DIR"
```

Run the normal cases first (or switch Safari back to normal beforehand). A
private case switches to Private Browsing if needed and verifies the tab is private.
The runner leaves Safari in its final browsing mode.
Use both an iPhone and an iPad simulator. The runner creates a fresh loopback
origin and fixture state for every case. If XCTest repeatedly waits for Safari
animations and times out before reaching an assertion, reboot only your test
simulator and rerun that case.

The test makes **Add comment** the first interaction with the page, taps once
after placement is ready, and requires an actual pin. It moves the empty draft's
pin, types, posts, reloads, edits, undoes a delete, reloads, deletes for real, and
checks again after reload. The fixture independently verifies one create, one
edit, and one delete for the same ID, with the moved anchor and both comment
texts in the request ledger. Undo must not send a delete.

The fixture renders the real Public and invited guest shells and uses the real
placement script inside their opaque frames. Authentication and storage on the
server are simulated. It opens only loopback listeners and does not use any real
account, publication, comment, or Cloudflare endpoint. Logs, the request ledger,
and the Xcode result stay in the reported scratch directory.

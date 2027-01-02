# Make pages and decks

Creates private pages, decks, documents and interactive artifacts in a project, keeps revisions, and sends owner comments back to the chat.

Status: Works right after install, A few taps — Works right after install on a fresh Mac workspace (plugin seeded); a paired older server may need Unbound Artifacts installed. Creating/commenting is A few taps; creation time varies.

Devices: Mac, iPhone, iPad.

You need: Native OpenCode artifact API and the owning project/server; optional **Settings** → **Connections** → **Add a connection or skill** → **Plugins** → **Unbound Artifacts** → **Install** for the Make skills and verified revision capture. Chat model provider bills ordinary use; the local artifact feature has no separate fee. About 1–3 minutes to start; generation/render time varies.

## Steps

### create

- Open the owning project → **Artifacts** (the tab/page label; some agent/plugin copy calls it **Make**) → **New artifact** (+) if the idea box isn't showing.
- Choose an **Artifact type** (for example **Web page**, **Document**, **Presentation**, **Spreadsheet**, **Design**, **Whiteboard**, **Motion**, **Data**), enter **Describe your idea**, then **Send** (or **Add to chat draft** and review/send in chat).
- Reopen the result in the chat card or **Artifacts**; **Project files** is separate.
- A normal file written to the project is not a native artifact.

### owner comments

- In the artifact preview tap **Comment**, then tap a part or select words; type or dictate **What should change?**, and choose **Add comment** (or **Save** when editing).
- For a whole page where offered, use **Add a note**.
- Tap **Send to chat**; look in the originating chat under Comments on the artifact.
- Interactive answer artifacts have a separate **Send answers** action and report **Answers sent**.

### send a copy

- Open an artifact → **Share** (sometimes under **File options**) → **Send a copy** → choose a system share destination.
- Pin an item with **Pin** if you want it handy.
- A copy can be forwarded and is not revocable; it does not give access to the server.

## Check that it worked
The deliverable opens in **Artifacts** with its preview/type, revisions appear where supported, **Send to chat** adds Comments on the artifact to the owning chat, and a shared copy opens outside the app.

## If something goes wrong

- Empty list → check the owning project/workspace and **Refresh**/**Try again**.
- Only a disk file → ask the agent to publish through the native artifact API.
- Plugin says **Configured** rather than **Installed** → use **Check status**; don't reload the server casually.
- Can't mark an exact target → use whole-page **Add a note**; earlier revision → choose **Open version [number]**; destination chat archived/deleted → it can't receive the comment.
- Delivery uncertain → **Retry** the existing review (it checks whether it arrived) and inspect chat before resending.
- Unsupported preview → **File options** → **Share** or open the original in a compatible app.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Plugins: unbound://settings/connections/plugins

## Agent notes

Check first (read-only): Read `GET /api/experimental/artifacts` and `GET /api/plugin` with `location[directory]` set on both to the project’s absolute path. Verify each response’s `location.directory` matches before reporting the artifact library or active `unbound.artifacts`. Don’t edit, delete or share from a check.

Who does what: Agent creates/updates artifacts through native artifact tools and can read comments/revisions; person reviews, taps **Comment**/**Send to chat**, and chooses where a copy goes.

Data and state: Artifact payloads and files stay on the paired server/project; revisions are archived under the project's `Artifacts/Versions/<title> - <10 hex>/Revision N/` with a manifest. A **Send a copy** goes wherever the system share sheet sends it; a public link is separate (`public-links`). Captions/comments reference the exact version/snapshot; owner comments are not visible to artifact visitors unless you send them elsewhere.

Not verified: Real artifact creation/revision/comments on a signed iPhone/iPad and fresh public server; confirm with a disposable page and a comment back to chat.

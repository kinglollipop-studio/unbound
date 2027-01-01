# Remember across chats

Lets the coordinator keep shared notes for preferences and decisions across chats on this server.

Status: Works right after install — Works right after install on a fresh Mac workspace; an older/remote workspace inherits that host's setup.

Devices: Mac, iPhone, iPad (server-side feature).

You need: New local Mac workspace or remote server with shared home memory enabled; no separate plugin subscription. Daily cleanup can send recent text across projects to its inference model and use that provider's quota/API billing. About 1–2 minutes to ask/save/test; daily timing is separate.

## Steps
- In the coordinator chat say “Remember [non-sensitive fact] for this project only” or “in all projects.” Ask it to confirm where the note was saved.
- Test recall in a new chat for the same project.
- Toggle at **Settings** → **Server** → **Advanced** → **Experiments** → **Shared home memory**.
- **Session full-text search** is a different toggle.

## Check that it worked
The coordinator confirms the saved location and recalls the detail in a new conversation in the same project; another project does not read it.

## If something goes wrong

- No recall → check the toggle, selected server, and project; ask the agent for the actual note location/scope.
- A summarized reply is not proof a note was saved.
- Old name-only project folders are not automatically migrated.
- New server/old workspace won't inherit another host's memory; don't enable cross-project processing without permission.
- Turning memory off does not delete saved notes or prompt context already present.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Server: unbound://settings/server
- Advanced: unbound://settings/advanced

## Agent notes

Check first (read-only): Read-only inspect OpenCode's shared home/notes directory and config for `home_memory`; a recall test is a read-only question but creates a session, so ask before doing it.

Who does what: Person decides what is worth remembering and whether cross-project cleanup is allowed; agent can save/recall notes when asked and explain scope.

Data and state: Notes live in the OpenCode shared home on the server (current coordinator scopes project notes by sidebar session ID, not title). This is not a security boundary. Daily cleanup may send selected recent chat text to the configured model. Optional Hindsight semantic recall is not part of the default install.

Not verified: Same-project recall and no cross-project reading in a fresh isolated profile; confirm with a non-sensitive test fact and a second project.

# Google Drive for OpenCode

## Accounts and setup

This optional server-side plugin needs the owner's Google account, a free Google Cloud OAuth desktop client (Client ID and Client secret entered by the owner in the chat setup form, or supplied through the plugin's RPC), and Google Drive connected in Unbound's Settings → Connections. The plugin adds Google's own Drive MCP server once a key is saved and downloads Google's `gwscli` binary from Google on first use; no Google credentials, client IDs, or account IDs are built into the package. Files are saved under a main Drive folder named `Unbound` and a folder per project. Optionally set `avoid` to a list of Drive folder names that conversations must leave alone (default `[]`; for example `["Server backup"]`). The plugin stores its OAuth client in OpenCode's plugin storage; revoke the client at Google and remove the key from Connections to disconnect.

Conversations save finished files to the owner's Google Drive and work on files from it. Files go straight
between the server and Google, never through a model.

- Google's own [Drive MCP server](https://developers.google.com/workspace/drive/api/guides/configure-mcp-server) finds, reads, organizes and shares. The plugin adds it once there is a key; OpenCode keeps the sign-in.
- `drive_save` and `drive_open` move whole files with Google's `gwscli`, which the plugin downloads from Google the first time. Google applies [usage and size limits](https://developers.google.com/workspace/drive/api/guides/limits). Google's CLI does not offer partial downloads: an interrupted download starts over on the next try.
- Files go to a folder for each project, inside one main folder. Both are kept by Google's ID, so they can be renamed or moved in Drive. If one is in the trash or gone, the owner is asked. It is never replaced silently.
- Unbound reads files in a chat through the read-only `fileInfo`, `fileStart`, `fileChunk` and `fileFinish` calls, using the same Google sign-in and no wider rights. Google Docs, Sheets and Slides are copied out as PDF. A folder or unsupported Google item, a file outside the sign-in, or an excluded folder gives a reason instead. The server keeps one temporary copy only while the app reads it, deletes it when the app finishes, and clears abandoned copies after 30 minutes.
- A file counts as saved only when Google reports the same size. `drive_open` also checks this size for ordinary files when Google provides it. With `delete_here`, the server's copy is deleted after a fresh download from Drive turns out identical. Google's CLI does not expose Drive's checksum fields. Files that Git tracks, anything behind a link and files that changed meanwhile stay.
- Saving again from the same path adds a version. Another file with the same name gets a number, because Google drops old versions after about 30 days.
- A file that can't be sent is copied to `$XDG_DATA_HOME/unbound/drive-waiting` (`~/.local/share/unbound/drive-waiting` by default) and sent later, and only to the Google account it was saved for.
- If an upload stalls, times out or loses its connection, Unbound checks its exact destination before retrying. A known receipt is checked by ID and size. Otherwise it checks the attempted name, folder and upload window, or the revision target's ETag. A complete negative result or an unchanged ETag allows an automatic resend, but a matching search result or a changed ETag never counts as saved. A late Drive result can still race a negative check. A lookup that cannot decide, or a queued upload that returns the wrong size or a trashed file, leaves the waiting copy held and tells the owner. Choosing Retry upload starts over and may create a second copy. Discard removes the waiting copy, which may be the only complete copy. The stall check watches file and network I/O on Linux and download progress on other platforms.
- While queued files drain, one round reuses the checked project folder, its subfolders and a single folder listing when several files go to the same folder instead of looking each up again for every file. The first file also verifies the current ancestry, rather than trusting the parent ID saved in settings; later files in the round reuse that check. A shared listing that is incomplete after at most six requests falls back to exact-name searches. The upload's own ID and size are used where Google returns them, otherwise one metadata check confirms it. Requests for one file vary with folder depth, collisions and whether Google sends a usable receipt.
- Uploads of 64 MiB or more use 16 MiB chunks to make fewer upload requests. If Google explicitly reports that the daily free requests are used up, the running plugin keeps waiting files and stops issuing Drive commands for that client until midnight Pacific. A temporary rate limit still uses the normal retry interval. This does not change retries made by Google's own tools.
- Google's current CLI ends a download request after about 60 seconds, even if it is still receiving bytes. Once this server has measured a successful large download, Unbound uses its fastest recent measurement to warn and skip downloads (including comparison for `delete_here`) that are expected to exceed that deadline. With no recent measurement it cannot predict that time. Downloads of unknown size still need free space and stop if the reserve runs low.

## Setup

Add the package to `plugins`. Then ask a conversation to connect Google Drive, or use Unbound's Connections page. The
owner makes a free key at Google that works only for their account, then signs in.

| Option | Meaning |
| --- | --- |
| `avoid` | Names of Drive folders that are off limits, with everything in them, to this plugin and to Google's own tools. `[]` unless set; for example `["Server backup"]`. |

Before upgrading an existing installation, put any backup-folder names you previously relied on the plugin to exclude in its `avoid` option. A new installation does not exclude any folder by name until you set `avoid`.

## Tests

```sh
node --test
python3 -B test_drive_2_6_7.py --opencode "$(command -v opencode)"
```

The second runs a private copy of OpenCode with a pretend Google and a scripted model. It makes no outside requests.

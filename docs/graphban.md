# Use Graphban with Unbound

Graphban is a task board and memory for agents that you run on your own computer or server. The Graphban connection lets OpenCode read and update the board through Graphban's MCP endpoint at `/api/mcp`. Unbound does not include a Graphban address or any Graphban code.

## Add Graphban in Unbound

1. Open **Settings** → **Connections** and search for **Graphban**.
2. Enter the address of your own Graphban server, such as `http://localhost:8000`, `https://graphban.example.com:8443` or the full `/api/mcp` address. A base address is completed with `/api/mcp`. OpenCode runs on the computer or server you connect to, so `localhost` means the machine running OpenCode, not the phone or Mac showing Unbound.
3. Connect with either:

   - **An API key.** In Graphban, open **Settings** → **API Keys**, create a key for your project, and paste it into **API key (optional)**. A key works with `http://` and `https://` addresses. OpenCode saves the key on its host.
   - **Browser sign-in.** Leave the key empty and choose **Connect**. This needs an `https://` address. OpenCode opens Graphban's approval page, where you pick one project and read-only or read-and-write access. If the browser lands on a `127.0.0.1` address that cannot answer on your device, copy that address and paste it into the sign-in sheet.

   If Graphban uses its own certificate authority, install `graphban-box-ca.crt` (Graphban **Settings** → **This box** → **HTTPS**) on the machine running OpenCode, and on the device whose browser opens the approval page. For a Node-based client, point `NODE_EXTRA_CA_CERTS` at the file; OpenCode may need it in its service environment.

4. Unbound checks the connection before closing the form. A refused key, an unreachable server or a wrong address is named in the form and the unfinished connection is removed. You can correct the value and try again.

A read-only key offers about half as many tools on the board. Ordinary OpenCode loads MCP tools on demand through Code Mode, so the whole Graphban manifest does not enter every prompt: a connected Graphban server adds roughly 100 tokens to an agent's start. Keeping OpenCode's default Code Mode for the server is the lightest good setup; turning it off puts every tool schema into each request.

Adding Graphban also adds its short agent skill to OpenCode's `skills` setting ([the skill file](graphban-skill/graphban/SKILL.md)). Agents see the skill by default and load it when the user asks about the board, so they take a task, keep it updated and finish it through review without being told how. Agents using the skill are told not to duplicate work that already lives in Unbound's own plans.

## Remove Graphban

Remove the connection in **Connections** or its details page. Unbound removes the OpenCode configuration, the Graphban skill source when no other Graphban connection remains, and the server's saved sign-in. A key you pasted is stored only in that OpenCode configuration. The saved sign-in is kept when another server still uses the same integration, and sign-in cleanup runs only for connections with the user's own address (Graphban and Recap), because OpenCode cannot tell whether another project uses the same server name and address. In Graphban, you can also end a signed-in client under **Settings** → **API Keys** → **Connected clients**.

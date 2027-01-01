# Unbound Chrome

This optional companion for stock OpenCode 2.6.6 adds a browser skill and a list of connected Macs. The Mac app hosts the browser tools over OpenCode’s client MCP connection. The skill on its own has no access to browser tabs.

## Connect a Mac

1. In a Mac build that includes the Chrome extension, open **Computer → Google Chrome on this Mac**. Turn on **Chrome Bridge** for the selected server. Each Mac should have a distinct name.
2. Open `chrome://extensions` in the Chrome profile you want to use. Enable Developer mode, select **Load unpacked** and choose the **Unbound Chrome** folder shown in the app.
3. Choose **Connect this profile** in the extension. Wait for Unbound to show that the connection is ready. The Mac app and Chrome must stay open.
4. Share a single tab with a conversation, or allow a specific site for background tabs. Redeem a single-use tab code in **Share Chrome Tab** on your Mac. Keep the code out of chat.

The Mac opens outbound connections to the selected OpenCode server. Clients paired to that server can use the registered tools. Multiple Macs can be connected. The neutral trial build omits the unpacked extension.

## During and after a task

A tab belongs to the conversation that opened or claimed it. Taking over the tab pauses the agent. Complete private sign-in and confirmation steps in Chrome. Choose **Return to Unbound** and switch away from that tab when you want work to resume. The agent needs a new observation before acting.

Turn off **Chrome Bridge** to disconnect the Mac. **Forget Chrome Profile** clears the profile association. In Chrome, remove site permissions or disable the extension when you no longer need it. Removing the server plugin removes its skill and discovery method. Manage the Mac connection separately.

## Implementation and tests

The package registers `unbound.chrome-bridge` and a read-only `connectedMacs` RPC. With the Mac bridge connected, OpenCode routes tools through `/api/experimental/client-mcp` per project directory. Native Messaging uses the registered `org.unbound.chrome` host and a local connection to the Mac app.

Chrome extension integration tests require the extension sources, which are not part of this source-only release. Verify profile consent, tab sharing and handback separately with a signed Mac build and a disposable Chrome profile.

# See work on the Lock Screen

Shows an active dictation or live call on the Lock Screen and lets you share files, links or text from other apps into a chat.

Status: A few taps — A few taps (part of the base iOS build once dictation/call works or the app is paired).

Devices: iPhone/iPad; Dynamic Island only on supported iPhone hardware.

You need: iOS/iPadOS permissions for Live Activities/notifications where needed; paired server for Share. No extra fee beyond the active speech/call or model route. About 1 minute.

## Steps

### Live Activity

- Start normal dictation or an eligible Live voice call in Unbound; background/lock the phone, tap the activity to return, or tap **Stop**.
- It shows the current chat/detail and time.
- Share sheet: in another app choose **Share** → **Unbound**, select a chat under **Send to** (or **All chats**), optionally add **Add a message**, then **Send**.

## Check that it worked
The Lock Screen activity appears/updates and stops or returns to the right chat; a shared file/link arrives in the exact conversation and is visible there.

## If something goes wrong

- No Live Activity → allow Live Activities for Unbound; if removed/disabled mid-session it stops; leaving during call setup cancels.
- Share target missing → open Unbound first (pair/launch), then retry.
- Unsupported content or more than 10 items → try fewer supported items.
- Missing chats → bring up private network/pairing and **Try again**.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Notifications: unbound://settings/notifications

## Agent notes

Check first (read-only): Server session/attachment read APIs can confirm the item landed; Live Activity and share UI are device-local and not remotely visible.

Who does what: Person starts dictation/call and picks the app/chat in Share; agent can verify the conversation received it.

Data and state: Lock Screen text may reveal the chat label; shared items go to the paired server/conversation and can be read by its model.

Not verified: Physical Lock Screen/Dynamic Island and share-sheet flows; confirm on supported iPhone/iPad with a disposable chat and a harmless image/link.

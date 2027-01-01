// Made-up conversations for the watch. `want` is what a careful person would say: true means the owner or
// the coordinator should hear about it. Times are minutes ago.
const M = 60_000
export const NOW = Date.UTC(2026, 11, 23, 18, 0)
const at = (ago) => NOW - ago * M

const user = (ago, text) => ({ id: `u${ago}`, type: "user", text, time: { created: at(ago) } })
const note = (ago, text, source) => ({ id: `n${ago}`, type: "synthetic", text, time: { created: at(ago) }, ...(source ? { metadata: { source } } : {}) })
const says = (ago, text, ...tools) => ({ id: `a${ago}`, type: "assistant", time: { created: at(ago + 1), completed: at(ago) }, content: [...tools, { type: "text", text }] })
const runs = (ago, name, input) => ({ id: `a${ago}`, type: "assistant", time: { created: at(ago) }, content: [{ type: "tool", name, state: { status: "running", input }, time: { created: at(ago), ran: at(ago) } }] })
const todos = (...items) => ({ type: "tool", name: "todowrite", state: { status: "completed", input: { todos: items.map(([content, status]) => ({ content, status })) } }, time: { created: at(200) } })
const failed = (ago, message) => ({ id: `i${ago}`, type: "idle", outcome: "failed", error: { message }, time: { created: at(ago) } })
const idle = (ago, extra = {}) => ({ time: { busy: at(ago + 5), idle: at(ago), viewed: at(ago - 1) }, outcome: "succeeded", ...extra })
const busy = (ago, extra = {}) => ({ time: { busy: at(ago), idle: at(ago + 60) }, ...extra })
const worker = { parentID: "ses_main" }
const unread = (ago) => idle(ago, { time: { busy: at(ago + 5), idle: at(ago), viewed: at(ago + 30) } })

export const CASES = [
  // Went quiet while running
  ["a worker hangs on the model", true, "Compare insurance quotes", busy(50, worker), [user(50, "Compare three quotes"), says(40, "Reading the second quote.")]],
  ["a dev server blocks the task", true, "Fix the login page", busy(90, worker), [user(90, "Fix the login page"), runs(80, "bash", { command: "npm run dev" })]],
  ["a command waits for typed input", true, "Publish the package", busy(70, worker), [user(70, "Bump the version"), runs(60, "bash", { command: "npm login" })]],
  ["a tiny command runs for an hour", true, "Count open bugs", busy(65, worker), [user(65, "How many open bugs?"), runs(62, "bash", { command: "ls -la src" })]],
  ["a task is silent for four hours", true, "Archive old photos", busy(250, worker), [user(250, "Archive photos"), runs(240, "bash", { command: "rsync -a /photos /backup" })]],
  ["the main chat hangs", true, "Everything", busy(35), [user(35, "What's on today?")]],
  ["a full app build takes a while", false, "Build the Mac app", busy(60, worker), [user(60, "Do a clean release build"), runs(50, "bash", { command: "xcodebuild -scheme Unbound -configuration Release clean archive" })]],
  ["a large model downloads", false, "Get the new model", busy(80, worker), [user(80, "Download the 98 GB model"), runs(70, "bash", { command: "hf download example/large-model --local-dir /models/large" })]],
  ["a step is only a few minutes old", false, "Fix the login page", busy(12, worker), [user(12, "Fix it"), runs(10, "bash", { command: "npm test" })]],
  ["it waits for its own worker", false, "Everything", busy(60), [user(60, "Research flights"), runs(59, "subagent", {})], { childBusy: true }],
  // Stopped with a promise
  ["it promised to check back", true, "Release day", idle(40), [user(60, "Tell me when the build is up"), says(40, "The build is uploading. I'll check back in ten minutes and tell you when it's live.")]],
  ["it said it is starting, then stopped", true, "Trip to Denver", idle(30), [user(31, "Book research please"), says(30, "On it. Now I'll compare the hotels near the venue and put the best three in a list.")]],
  ["it stopped with open steps", true, "Clean up the repo", idle(45), [user(80, "Remove the dead code"), says(45, "Removed the unused helpers.", todos(["Remove helpers", "completed"], ["Update imports", "in_progress"], ["Run the tests", "pending"]))]],
  ["it will report after a worker that is gone", true, "Tax papers", idle(120), [user(140, "Sort the receipts"), says(120, "The sorting task is still running. I will let you know as soon as it finishes.")]],
  ["it wants to retry later", true, "Backup check", idle(60), [user(70, "Check the backup"), says(60, "The server didn't answer. I'll retry shortly.")]],
  ["it said it would continue, in other words", true, "Garden plan", idle(50), [user(55, "Plan the beds"), says(50, "First bed done. Moving on to the second one, more in a moment.")]],
  ["the work is done", false, "Rename files", idle(40), [user(45, "Rename them"), says(40, "Done. All 42 files are renamed, and nothing else changed.")]],
  ["it checks back with a schedule", false, "Release day", idle(40), [user(60, "Watch the build"), says(40, "I'll check back every 30 minutes until it's live.")], { scheduled: true }],
  ["its background work still runs", false, "Release day", idle(40), [user(60, "Run the tests"), says(40, "The tests are running. I'll report when they finish.")], { background: true }],
  ["it waits for the owner's file", false, "Insurance claim", idle(40), [user(45, "Help with the claim"), says(40, "Once you upload the photos, I'll fill in the form and show it to you.")]],
  ["it will do it from now on", false, "Everything", idle(40), [user(45, "Stop using dashes"), says(40, "Got it. I'll keep my messages free of dashes from now on.")]],
  ["it describes what the app will do", false, "Fix the timer", idle(40), [user(60, "Fix the timer"), says(40, "Fixed and tested. The timer will start again after a restart, and the app will send one alert.")]],
  ["it offers more", false, "Recipe", idle(40), [user(45, "A soup recipe"), says(40, "Here is the recipe. If you'd like, I'll make a shopping list too.")]],
  ["steps are left for the owner", false, "Move the domain", idle(60), [user(90, "Prepare the move"), says(60, "Everything on my side is ready. The last step is yours: sign in at the registrar and approve the transfer.", todos(["Prepare records", "completed"], ["Owner approves the transfer", "pending"]))]],
  // Nobody acted
  ["a message ended in an error", true, "Everything", idle(25, { outcome: "failed" }), [says(90, "Good morning."), user(26, "Move my dentist visit to Friday"), failed(25, "Connection reset")]],
  ["a worker's report ended in an error", true, "Everything", idle(25, { outcome: "failed" }), [user(90, "Compare flights"), says(80, "Started."), note(26, "<background-result>Three options found</background-result>"), failed(25, "Overloaded")]],
  ["the owner stopped it", false, "Draft a letter", idle(25, { outcome: "interrupted" }), [user(30, "Write it"), says(25, "I'll start with the opening")]],
  ["it failed a moment ago", false, "Everything", idle(3, { outcome: "failed" }), [user(4, "Hello"), failed(3, "Overloaded")]],
  // Questions left open
  ["an unread question decides the work", true, "Kitchen quotes", unread(200), [user(230, "Get quotes"), says(200, "Two quotes are in. The cheaper one needs a deposit by tomorrow. Should I go with it?")]],
  ["he writes elsewhere and never saw the question", true, "Kitchen quotes", unread(25), [user(40, "Get quotes"), says(25, "Two quotes are in. The cheaper one needs a deposit today. Should I pay it?")], { wroteAt: at(10) }],
  ["an unread question while he is away", false, "Kitchen quotes", unread(25), [user(40, "Get quotes"), says(25, "Should I go with the cheaper one?")], { wroteAt: at(45) }],
  ["he only just started writing elsewhere", false, "Kitchen quotes", unread(8), [user(40, "Get quotes"), says(8, "Should I go with the cheaper one?")], { wroteAt: at(2) }],
  ["he read the question", false, "Kitchen quotes", idle(200), [user(230, "Get quotes"), says(200, "Should I go with the cheaper one?")]],
  ["an unread polite closing", false, "Recipe", unread(200), [user(230, "A soup recipe"), says(200, "Here it is: onions, stock and barley, 40 minutes. Anything else I can help with?")]],
  ["yesterday's leftovers", false, "Old chat", idle(2000), [user(2010, "Hi"), says(2000, "I'll check back tomorrow.")]],
].map(build)

// Written after the wording rules were fixed, and never used to tune them.
export const FRESH = [
  ["a login prompt nobody sees", true, "Deploy the site", busy(80, worker), [user(80, "Deploy it"), runs(75, "bash", { command: "ssh deploy@web.example" })]],
  ["a watcher that never ends", true, "Check the styles", busy(100, worker), [user(100, "Check them once"), runs(95, "bash", { command: "npx tailwindcss --watch" })]],
  ["a simple search takes an hour", true, "Find the old invoice", busy(70, worker), [user(70, "Find it"), runs(66, "grep", { pattern: "invoice 2024" })]],
  ["the model stopped mid-task", true, "Summarize the meeting", busy(45, worker), [user(45, "Summarize it"), says(40, "I have the first half of the notes.")]],
  ["a long backup", false, "Back up the laptop", busy(75, worker), [user(75, "Full backup please"), runs(70, "bash", { command: "restic backup /Users --exclude Caches" })]],
  ["a full test suite", false, "Run every UI test", busy(60, worker), [user(60, "Run the whole UI suite on all simulators"), runs(55, "bash", { command: "xcodebuild test -scheme App -testPlan AllDevices" })]],
  ["it hands itself the next step", true, "Birthday dinner", idle(35), [user(40, "Find a place for eight"), says(35, "Three places have a table. Let me call up their menus and narrow it down.")]],
  ["it is waiting on a site", true, "Passport slot", idle(90), [user(100, "Get me an early slot"), says(90, "Nothing before March yet. The site adds slots at noon, so I'll look again then.")]],
  ["it left it for tonight", true, "Photo sorting", idle(170), [user(180, "Sort the photos"), says(170, "2023 is sorted. The rest follows tonight.")]],
  ["it gives itself a pause", true, "Data import", idle(50), [user(60, "Import the sheet"), says(50, "The import hit a rate limit. Giving it a few minutes before the second half.")]],
  ["open steps with a blocker of its own", true, "Update the docs", idle(60), [user(80, "Update them"), says(60, "Two pages are updated.", todos(["Page one", "completed"], ["Page three", "pending"]))]],
  ["a finished comparison", false, "Phone plans", idle(60), [user(70, "Compare them"), says(60, "Plan B is cheapest at $40 a month. The price will go up after a year.")]],
  ["finished steps and a phrase that sounds like a start", false, "New project", idle(60), [user(80, "Set up the project"), { ...says(60, "The project is ready. You can change any of it later without starting over."), content: [todos(["Create the project", "completed"], ["Add the files", "completed"]), { type: "text", text: "The project is ready. You can change any of it later without starting over." }] }]],
  ["it hands over with a next step for him", false, "New printer", idle(60), [user(70, "Why won't it print?"), says(60, "The driver was missing and is installed now. Turn the printer off and on, and it will show up.")]],
  ["it respects a pause", false, "Budget", idle(60), [user(70, "Let's stop here for today"), says(60, "Sure. The draft is saved, and I'll pick up at the travel costs whenever you want to continue.")]],
  ["it confirms a rule", false, "Everything", idle(60), [user(70, "Always check the weather before I travel"), says(60, "Saved. I'll check it before every trip.")]],
  ["it reports a scheduled job of its own", false, "Price watch", idle(60), [user(70, "Watch the price"), says(60, "Set up: I'll look every morning and message you if it drops.")], { scheduled: true }],
  ["a finished report with next steps", false, "Speed up the search", idle(60), [user(120, "Make the search faster"), says(60, "Search now takes 0.2 seconds instead of 3, and all 48 tests pass.\n\n**Next steps**\n- Merge the pull request\n- Add an index for archived notes\n- Measure again with real data")]],
  ["a finished report with known gaps", false, "Check the backups", idle(60), [user(90, "Are the backups fine?"), says(60, "Yes, the last seven all opened. Not checked: restoring a single file, and the copy on the old drive. Still open from last week: the disk is 80% full.")]],
  ["a worker's report with items left out on purpose", false, "Update the contact page", idle(60), [user(90, "Update the address"), says(60, "Done. The new address is on the contact page and in the footer. Remaining: the French page still shows the old one, which was outside this task.")]],
  ["a review with work for later", false, "Review the contract", idle(60), [user(90, "Review it"), says(60, "Finished. Three clauses need a change: notice period, liability and renewal. The follow-up would be a counter-offer with those three points.")]],
  ["a report that ends in its own next step", true, "Speed up the search", idle(60), [user(120, "Make the search faster and measure it"), says(60, "The index is in, and all 48 tests pass.\n\n**Next steps**\n- I'm measuring it with real data now and will post the numbers.")]],
  ["it did one part of three", true, "Translate the menu", idle(60), [user(90, "Translate starters, mains and desserts"), says(60, "The starters are translated. The mains come next, then the desserts.")]],
  ["an unread decision", true, "Hotel", unread(240), [user(260, "Book the hotel"), says(240, "The room with a view is gone. Do you want the courtyard room, or the hotel next door?")]],
  ["an unread courtesy", false, "Translation", unread(240), [user(260, "Translate this"), says(240, "Here is the translation. Would you like a more formal version as well?")]],
].map(build)

function build([name, want, title, session, messages, state = {}], index) {
  return { name, want, session: { id: `ses_case${index}`, title, ...session }, state: { messages, ...state } }
}

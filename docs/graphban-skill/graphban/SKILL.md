---
name: graphban-board
description: Use the connected Graphban board to take, update and finish tasks tracked there. Use when the user asks what is next on their board or asks to work on a Graphban task. Do not mirror work that already lives in Unbound's plans.
---

# Working with the Graphban board

Use the graphban tools when the user asks about the board or when this project's work is tracked in Graphban.

- Look before creating: call get_context, then search_items or get_backlog. Read get_item_details before working an item. Do not create a task for work that already exists in Unbound's own plans, chats or task list, and do not mirror every plan into Graphban.
- Take a task: register this process with register_agent first, passing the project's Git branch when it is a Git repository, and use the returned agent_id. Then claim one ready item with claim_next so two agents do not take the same task. Call heartbeat while you hold it if work takes longer than a few minutes.
- Update it: keep the status accurate (in_progress, blocked with a blocker, review when finished) and add short notes or evidence. Put acceptance as a list under ## Acceptance.
- Finish it: move finished work to review with update_item, including the branch or a pull-request link as evidence. A reviewer needs something to read. Graphban normally needs an independent reviewer to sign_off to done, so leave it in review unless the board allows you to close it or the user asks. If you cannot continue, release_item with a reason.
- Report back with the item id, new status and anything waiting on the user.

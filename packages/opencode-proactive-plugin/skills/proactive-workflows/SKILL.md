---
name: proactive-workflows
description: Run silent proactive checks, update Morning Brief notes, and propose grounded suggested tasks for this OpenCode project.
---

# Unbound Proactive Workflows

Use these project-scoped native tools when checking what needs attention in a project:

- `unbound_proactive_check`: Deterministic silent check intended for recurring OpenCode Code Mode schedules (`await tools.unbound_proactive_check({}); return null;`). Computes a canonical state hash and makes **zero** model calls when nothing changed (and zero model calls by default even when state changes).
- `unbound_proactive_scan`: Read-only snapshot of channels, child tasks, pending forms, unfinished `todowrite` items, and VCS status for this project directory.
- `unbound_proactive_propose_task`: Upsert one grounded, evidence-backed Suggested Task card into this project's `ctx.storage`. Do not start tasks automatically; the user starts them explicitly with the **Start** button.

Rules:
- Keep every suggestion scoped to the current project directory and root channel.
- Never start or wake sessions from this skill.
- Always include concrete evidence (task title, todo item, pending form, or changed file path).

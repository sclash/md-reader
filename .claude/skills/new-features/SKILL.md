---
name: new-features
description: Use when the user asks to add one or more features to md-reader, invokes /new-features, $new-features, or @new-features, or references a FEATURES.md-style feature list.
---

# New Features

## Overview

Turn feature requests into explicitly approved work. This skill is project-specific to
`md-reader`: `AGENTS.md` and `DESIGN.md` §17 (user-owned UX decisions) still govern, along with
the performance budgets and limits.

A feature request is input, not approval. Never plan or write code before the user approves the
feature at the Decision step.

## Choose the Workflow

- One feature (inline description or one item in a referenced file) → **Single Feature Workflow**.
- Two or more features in the argument or file → **Multiple Feature Workflow**.

If the user passes a file reference such as `@./FEATURES.md` or a path, read the whole file first
and split it into its numbered/heading feature items. Preserve their order and names.

## Single Feature Workflow

Run these steps in order. Do not skip a step.

1. **Verify feasibility.** Inspect the relevant repository areas before answering: current
   behavior, affected modules in `src/`, related ADRs in `docs/DESIGN.md`, limits in
   `src/limits.zig`, tests/goldens/bench budgets in `AGENTS.md`, and whether the feature conflicts
   with settled decisions. Report concrete evidence with file paths. If it conflicts or cannot fit
   the architecture, say so explicitly.
2. **Challenge the request.** Find every gap that affects what the feature must do: scope,
   user-visible behavior, edge cases, interactions with existing modes/keys/themes/tabs/windows,
   user-owned UX choices, limits, compatibility, and migration. Ask specific concrete questions.
   Do not silently fill gaps; if the user delegates a choice, propose defaults and ask for
   confirmation.
3. **Decision.** Present a short summary (feasibility verdict, open questions, proposed scope) and
   ask the user to choose **APPROVE** or **DISCARD**. Wait for the user's explicit choice. Do not
   write a plan or code before it.
4. **DISCARD.** Make no changes. Report that the feature is discarded and end the session for that
   feature.
5. **APPROVE.**
   1. **REQUIRED SUB-SKILL:** Use `writing-plans` to write the implementation plan. The plan must
      include creating and working in a new git worktree via `using-git-worktrees` (follow that
      skill's consent and worktree steps).
   2. Present the plan to the user and get explicit approval before implementing anything.
   3. Implement the approved plan in the new worktree. Follow the project Definition of Done in
      `AGENTS.md`: build Debug and ReleaseSmall, run `zig build test`, `zig build golden` (inspect
      updated PNGs), run `zig build bench` when touching hot paths, and update
      ROADMAP/DESIGN/zig-0.17/wiki with the code.

## Multiple Feature Workflow

If the user supplies multiple features (for example `@./FEATURES.md`), you are the orchestrator,
not the implementer.

1. Read all features and list them back with one line each. Keep their order.
2. Before spawning any agent, ask the user for:
   - explicit authorization to spawn one agent per feature;
   - the model and provider each agent must use;
   - confirmation after giving a cost estimate (number of agents, expected scope).

   Do not spawn until the user answers. Follow their model/provider instructions exactly.
3. Use the `herdr` skill to create one `herdr` window/pane per feature, with one agent per feature.
   Give each agent one feature and instruct it to follow the Single Feature Workflow in this
   skill. Do not implement features yourself.
4. Monitor the agents with `herdr`. Relay their feasibility findings, questions, decisions, and
   plan approvals to the user; never answer user-decision steps for them. Stop any agent that
   tries to proceed without the required approval.
5. Each agent runs Steps 1–5 for its own feature. Report each feature's state (blocked, awaiting
   decision, planning, approved, done) to the user as it changes.

## Red Flags

| Thought | Reality |
|---|---|
| "The request is clear; I'll start coding" | Steps 1–3 are mandatory. Clarify gaps before any plan or code. |
| "I'll write the plan while waiting for approval" | Planning happens only after APPROVE, using `writing-plans`. |
| "The user said plan it, so I can implement" | Implementation starts only after the plan is approved, in a worktree. |
| "I can spawn all features in parallel" | Ask for authorization, model/provider, and cost first; use `herdr` and one worktree per implementation. |
| "FEATURES.md is the approved spec" | A feature list is input; each feature still needs its own decision. |

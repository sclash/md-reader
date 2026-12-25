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
   4. **Check the Neovim integration.** If the feature touches IPC frames/protocol, CLI flags,
      `mdr --daemon` behavior, buffer/cursor/close/open semantics, or Neovim commands/options
      (`MdrOpen`, `MdrClose`, `MdrQuit`, `MdrToggleSync`, `setup()`):
      - Update `editors/nvim/lua/mdr/init.lua` in the same change and run `zig build nvim-test`.
      - If the plugin-facing contract is breaking (IPC protocol/version, frame types or
        payloads, command names), bump `PROTOCOL_VERSION` on both sides, keep the server's error
        path clear for old clients, and document the required upgrade in `editors/nvim/` and the
        plugin README.
      - Mirror the changed plugin files to `sclash/md-reader.nvim` (manual sync), commit and
        push that repo, and note its new commit for the dotfiles step.
      - If nothing plugin-facing changed, explicitly report "no Neovim integration impact".
   5. **Merge and publish a release.** Once the implementation is complete, verified, and accepted:
      - Merge the feature branch into `main` and push it.
      - Bump `.version` in `build.zig.zon` and update the version/release references in
        `AGENTS.md`, `README.md`, `docs/ROADMAP.md`, and `docs/wiki/Installation.md`. Commit as
        `chore: release vX.Y.Z`, create an annotated tag (`git tag -a vX.Y.Z -m "mdr vX.Y.Z"`),
        and push the commit and tag (`git push origin main vX.Y.Z`).
      - Publish the GitHub release with
        `gh release create vX.Y.Z --title "mdr vX.Y.Z" --notes "<summary; Bumps mdr to X.Y.Z.>"`.
      - Compute the release source SRI hash for the dotfiles pin:
        `nix-prefetch-url --unpack https://github.com/sclash/md-reader/archive/refs/tags/vX.Y.Z.tar.gz | xargs nix hash convert --hash-algo sha256 --to sri`.
   6. **Update the system configuration in `~/dotfiles`.** Follow `~/dotfiles/AGENTS.md`
      (worktree, checks, and user approval before committing/pushing):
      - Always update `~/dotfiles/nixos/programs/mdr.nix`: set `mdrSrc.rev = "vX.Y.Z"` and
        `mdrSrc.hash` to the SRI hash from the previous step; commit
        `chore: bump mdr to vX.Y.Z`.
      - If the feature made structural changes to the configuration (new, changed, or removed
        options/keys, schema, defaults, or NixOS/home-manager options), also update
        `~/dotfiles/mdr/config.toml` (regenerate it from the new release with
        `MDR_CONFIG="$HOME/dotfiles/mdr/config.toml" mdr --write-config --force`, or edit it to
        match) and the corresponding `~/dotfiles/nixos` configuration; commit those updates.
      - If the Neovim plugin changed, update `~/dotfiles/neovimrc/lazy-lock.json` to the new
        `md-reader.nvim` commit in the same dotfiles update.
   7. **Prompt the user to rebuild.** Tell the user the dotfiles are updated and ask them to
      rebuild the system themselves; never run the rebuild. Give them the `update` command
      (alias for `sudo env SUDO_USER="$USER" DOTFILES_HOME="$HOME" nixos-rebuild switch --flake ~/dotfiles/nixos#default --impure`).

## Multiple Feature Workflow

If the user supplies multiple features (for example `@./FEATURES.md`), you are the orchestrator,
not the implementer.

1. Read all features and list them back with one line each. Keep their order.
2. Before spawning any agent, ask the user for:
   - explicit authorization to spawn one agent per feature;
   - the model and provider each agent must use;
   - whether they prefer `herdr` or `tmux` for a new session with each agent in its own window;
   - confirmation after giving a cost estimate (number of agents, expected scope).

   Do not spawn until the user answers. Follow their model/provider instructions exactly.
3. Use the skill for the chosen multiplexer (`herdr` or `tmux`) to create a new session with
   one window per feature, running one agent per window. Give each agent one feature and
   instruct it to follow the Single Feature Workflow in this skill. Do not implement features
   yourself.
4. Monitor the session with the chosen tool (`herdr` or `tmux`). Relay their feasibility
   findings, questions, decisions, and plan approvals to the user; never answer user-decision
   steps for them. Stop any agent that tries to proceed without the required approval.
5. Each agent runs Steps 1–5 for its own feature. Report each feature's state (blocked, awaiting
   decision, planning, approved, done) to the user as it changes. Serialize merges, releases, and
   `~/dotfiles` updates one feature at a time (by the orchestrator or an agent it designates)
   so parallel agents never race on `main`, the version bump, or the release pin.

## Red Flags

| Thought | Reality |
|---|---|
| "The request is clear; I'll start coding" | Steps 1–3 are mandatory. Clarify gaps before any plan or code. |
| "I'll write the plan while waiting for approval" | Planning happens only after APPROVE, using `writing-plans`. |
| "The user said plan it, so I can implement" | Implementation starts only after the plan is approved, in a worktree. |
| "I can spawn all features in parallel" | Ask for authorization, model/provider, cost, and `herdr` vs `tmux` first; use one worktree per implementation. |
| "FEATURES.md is the approved spec" | A feature list is input; each feature still needs its own decision. |
| "The feature works; I'll stop here" | Merge, release, push, update `~/dotfiles`, then prompt the user to rebuild. |
| "The plugin is a separate repo, it'll still work" | Check Neovim impact, run `zig build nvim-test`, sync `sclash/md-reader.nvim`, and update `~/dotfiles/neovimrc/lazy-lock.json`. |
| "I'll run the rebuild for them" | The user rebuilds the system; prompt them with the `update` command. |

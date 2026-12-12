---
name: agent-skill-trigger-index
description: Load only when auditing or maintaining the complete agent-only skill trigger index.
user-invocable: false
metadata:
  internal: true
---

# Agent-only reference skills

These skills are not captain-invocable; load them only at their precise triggers.

- Each skill's own frontmatter `description` in `.agents/skills/<name>/SKILL.md` is the single owner of its human and model load triggers (never duplicate that list in prose here).
- The machine-readable deterministic wake trigger companion compiled by `bin/fm-skill-index.mjs` lives in `triggers.json` beside this file.
- `tests/fm-skill-turn-slice2.test.sh` enforces that `triggers.json` compiles cleanly into `index.v1.json` and that every Firstmate-internal skill it names exists under `.agents/skills/`.

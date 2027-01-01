# Claude Code Guidelines — Chezmoi Dotfiles

**This file redirects to the main AI agent guidelines.**

All rules for Claude Code (and other AI agents) are maintained in:

**→ See: [AGENTS.md](AGENTS.md)**

## This Repository

This is a **chezmoi-managed Linux system configuration** repository:
- Shell configs: `dot_bashrc`, `dot_bash_profile`, `dot_zshrc`
- Editor: `dot_vimrc`, `modify_dot_gitconfig` (enforces shared git defaults, keeps local edits)
- Window manager: `dot_config/i3/`
- Status bar: `dot_config/polybar/`
- Terminal: `dot_config/alacritty/`
- Multiplexer: `dot_config/tmux/`
- Display management: `bin/executable_xrandr_manager.bash`
- Systemd user services: `dot_config/systemd/user/` (rclone, restic, sshfs, syncthing)
- System utilities: `bin/executable_*.bash`, `bin/helper/`

## Quick Reference

| Need | Where |
|------|-------|
| All rules and policies | `AGENTS.md` |
| Chezmoi naming/workflow | `chezmoi-workflow` skill (`.claude/skills/chezmoi-workflow/SKILL.md`) |
| Code standards | `coding-standards` skill (`.claude/skills/coding-standards/SKILL.md`) |
| Test writing | `qa-automation` skill (`.claude/skills/qa-automation/SKILL.md`) |
| Orchestration workflow | Shared `orchestrator-mode` skill |
| Tortuga task operations | Shared `tortuga` skill; only on request |

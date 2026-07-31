#!/usr/bin/env bash
input=$(cat)
model=$(echo "$input" | jq -r '.model.display_name // .model.id // empty')
ctx=$(echo "$input" | jq -r '.context_window.used_percentage // empty' | cut -d. -f1)
cwd=$(echo "$input" | jq -r '.workspace.current_dir // .cwd // empty')

line="$model"
[ -n "$ctx" ] && line="$line | ${ctx}% ctx"

# If the branch encodes a Linear ticket (ID at branch start or after a type/
# prefix, e.g. ENG-1115-no-helm-in-tofu, chore/eng-81-scaffold), link it.
# The workspace slug is machine-local config, not tracked in dotfiles:
#   echo 'LINEAR_WORKSPACE=my-workspace' > ~/.claude/statusline-local.env
# Emitted as a plain URL so iTerm2 linkifies it (cmd-click).
[ -f "$HOME/.claude/statusline-local.env" ] && . "$HOME/.claude/statusline-local.env"
if [ -n "$LINEAR_WORKSPACE" ] && [ -n "$cwd" ] && [ -d "$cwd" ]; then
  branch=$(git -C "$cwd" branch --show-current 2>/dev/null)
  ticket=$(printf '%s' "$branch" | grep -oiE '(^|/)[a-z]+-[0-9]+' | head -1 | tr -d '/' | tr '[:lower:]' '[:upper:]')
  [ -n "$ticket" ] && line="$line | https://linear.app/$LINEAR_WORKSPACE/issue/$ticket"
fi

[ -n "$line" ] && echo "$line"

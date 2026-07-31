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
# The ticket ID is wrapped in an OSC 8 hyperlink so it stays short but
# clickable in iTerm2.
[ -f "$HOME/.claude/statusline-local.env" ] && . "$HOME/.claude/statusline-local.env"
if [ -n "$LINEAR_WORKSPACE" ] && [ -n "$cwd" ] && [ -d "$cwd" ]; then
  branch=$(git -C "$cwd" branch --show-current 2>/dev/null)
  ticket=$(printf '%s' "$branch" | grep -oiE '(^|/)[a-z]+-[0-9]+' | head -1 | tr -d '/' | tr '[:lower:]' '[:upper:]')
  if [ -n "$ticket" ]; then
    url="https://linear.app/$LINEAR_WORKSPACE/issue/$ticket"
    # BEL-terminated OSC 8 — Claude Code's own hyperlink rendering uses \a,
    # not the ST (\e\) terminator, so match it.
    link=$(printf '\033]8;;%s\a%s\033]8;;\a' "$url" "$ticket")
    line="$line | $link"
  fi
fi

[ -n "$line" ] && echo "$line"

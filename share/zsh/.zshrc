# mlrex shell integration: keep the user's own config, then add hooks
[ -f "$HOME/.zshrc" ] && source "$HOME/.zshrc"

# OSC 7: report cwd so the tab title can follow the directory
mlrex_precmd() {
  printf '\e]7;file://%s%s\a' "${HOST%%.*}" "$PWD"
}
# OSC 133;C: command start, so the title can show the running program
preexec() {
  printf '\e]133;C\a'
  mlrex_prev_cmd="$1"
}
precmd_functions+=(mlrex_precmd)

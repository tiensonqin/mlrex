# mlrex shell integration
[ -f "$HOME/.zshrc" ] && source "$HOME/.zshrc"
mlrex_precmd() {
  emulate -L zsh
  local LC_ALL=C dir='' byte escaped
  for byte in ${(s::)PWD}; do
    case "$byte" in
      [a-zA-Z0-9/._-]) dir+="$byte" ;;
      *) printf -v escaped '%%%02X' "'$byte"; dir+="$escaped" ;;
    esac
  done
  printf '\e]7;file://%s%s\a\e]133;A\a' "${HOST%%.*}" "$dir"
}
mlrex_preexec() { printf '\e]133;C\a' }
precmd_functions+=(mlrex_precmd)
preexec_functions+=(mlrex_preexec)

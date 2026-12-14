# Run with zsh -f. Stub both ends so completion never runs the installed keytap.
keytap() {
  case "$*" in
    (list) print -r -- $'-svc\t-alice' ;;
    ('list -- -svc') print -r -- $'-svc\t-alice' ;;
    ('list -- svc') print -r -- $'svc\t--\nsvc\tsam' ;;
    ('list -- options') print -r -- $'options\t--no-cache' ;;
    ('list -- two words') (( $# == 3 )) && print -r -- $'two words\tbob' ;;
    (*) return 1 ;;
  esac
}

compadd() {
  if [[ $1 == -a ]]; then
    print -rl -- "${names[@]}"
  else
    print -r -- "$2"
  fi
}

expect_completion() {
  local expected=$1
  shift
  local -a words=(keytap "$@")
  local CURRENT=$#words PREFIX=$words[-1]
  local actual=$(source completions/_keytap)

  if [[ $actual != "$expected" ]]; then
    print -u2 -r -- "FAIL  $words: expected $expected, got $actual"
    exit 1
  fi
}

expect_completion --no-cache get -
expect_completion '' set ''
expect_completion sam delete svc ''
expect_completion $'--\nsam' delete -- svc ''
expect_completion '' get options ''
expect_completion --no-cache get -- options ''
expect_completion -svc get -- -
expect_completion -alice get --no-cache -- -svc -
expect_completion -alice delete -- -svc ''
expect_completion bob get '"two words"' ''
print 'ok    zsh completion'

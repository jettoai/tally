#compdef ty tally
# ty completion, usable through compinit or sourced after compinit.

_ty() {
  local cmd=${words[2]} file line bin
  local -a commands legacy
  commands=('ls:list sessions' 'status:show status' 'cc:launch Claude' 'cx:launch Codex'
    'claude:launch Claude' 'codex:launch Codex' 'msg:native message' 'message:native message'
    'submit:type and press Return' 'clear:clear a session' 'wait:wait for a request'
    'restart:restart one Claude session' 'switch:change one session account' 'warning:quota alerts' 'hooks:event automation'
    'approval:show approval capabilities' 'send:type a line and press Return' 'read:read a session' 'help:show help'
    'install:install integration' 'doctor:check integration' 'repair:repair integration' 'uninstall:remove integration'
    '--help:show help' '--skill:show skill')

  # Only load a completion already installed on fpath, never generated shell code.
  if (( ! $+functions[_tally] )); then
    for file in $fpath/_tally(N); do
      autoload -Uz _tally
      break
    done
  fi
  if (( CURRENT == 2 )); then
    _describe -t commands 'ty command' commands
    if (( $+functions[_tally] )); then
      local -a words=(tally "${words[@]:1}")
      _tally
    else
      # Older installations expose their command list in the script. Treat it strictly as data.
      bin=$(whence -p ty)
      if [[ -x $bin ]]; then
        while IFS= read -r line; do
          if [[ $line =~ '^[[:space:]]*"([a-z][a-z0-9-]*):[^"$`\\]*"[[:space:]]*$' ]]; then
            legacy+=("$match[1]")
          fi
        done < <(command "$bin" completion backend-zsh 2>/dev/null)
        (( $#legacy )) && compadd -a legacy
      fi
    fi
    return 0
  fi
  if (( CURRENT == 3 )) && [[ $cmd == submit || $cmd == clear || $cmd == send || $cmd == read || $cmd == msg || $cmd == message || $cmd == restart || $cmd == switch ]]; then
    local -a targets
    bin=$(whence -p ty) || return 0
    targets=("${(@f)$(command "$bin" completion targets "$cmd" 2>/dev/null)}")
    [[ -z $targets[1] ]] || compadd -a targets
    return 0
  fi
  case $cmd in
    warning) _arguments '--threshold[remaining percent, 0 to 15]:percent:' '--messages[in-session warnings]:mode:(advice status off)' '--json[output JSON]' ;;
    hooks)
      if (( CURRENT == 3 )); then
        compadd list check test
      elif [[ $words[3] == test ]] && (( CURRENT == 4 )); then
        compadd wait.opened wait.updated wait.resolved session.ended account.low session.relaunched account.switched session.relaunch-refused provider.exhausted
      else
        _arguments '--run[execute matching local scripts]' '--provider[sample provider]:provider:(claude codex)'
      fi ;;
    restart) _arguments '--json[output JSON]' ;;
    switch) _arguments '--auto[select automatically]' '--json[output JSON]' ;;
    install|doctor|repair) _arguments '--dry-run[preview changes]' '--json[output JSON]' ;;
    uninstall) _arguments '--all[include user and project adaptations]' '--dry-run[preview changes]' '--json[output JSON]' ;;
    msg|message)
      (( ${words[(I)--]} > 0 && CURRENT > ${words[(I)--]} )) && return 0
      local -a words=(ty "${words[@]:2}")
      local CURRENT=$(( CURRENT - 1 ))
      _arguments '--dry-run[verify without sending]' '--file[read message from path]:path:_files' '--json[output JSON]' '1:target:' '*:text:'
      ;;
    submit)
      (( ${words[(I)--]} > 0 && CURRENT > ${words[(I)--]} )) && return 0
      local -a words=(ty "${words[@]:2}")
      local CURRENT=$(( CURRENT - 1 ))
      _arguments '--dry-run[preview]' '--json[output JSON]' \
        '--if[require state]:state:(idle)' '--wait[wait for result]' '--async[return request ID]' \
        '--timeout[wait limit in seconds]:seconds:' '1:target:' '*:text:'
      ;;
    clear)
      local -a words=(ty "${words[@]:2}")
      local CURRENT=$(( CURRENT - 1 ))
      _arguments '--dry-run[preview clear]' '--yes[confirm account or provider change]' '--json[output JSON]' '1:target:'
      ;;
    wait)
      local -a words=(ty "${words[@]:2}")
      local CURRENT=$(( CURRENT - 1 ))
      _arguments '--timeout[wait limit in seconds]:seconds:' '--json[output JSON]' '1:request ID:'
      ;;
    send)
      (( ${words[(I)--]} > 0 && CURRENT > ${words[(I)--]} )) && return 0
      local -a words=(ty "${words[@]:2}")
      local CURRENT=$(( CURRENT - 1 ))
      _arguments '--wait[wait for a reply]' '--timeout[wait limit in seconds]:seconds:' \
        '--result-text[include the reply]' '--no-queue[deliver immediately only]' '--json[output JSON]' '1:target:' '*:text:'
      ;;
    read)
      local -a words=(ty "${words[@]:2}")
      local CURRENT=$(( CURRENT - 1 ))
      _arguments '--lines[number of lines]:lines:' '--history[history lines]:lines:' '--json[output JSON]' '1:target:'
      ;;
    approval)
      local -a words=(ty "${words[@]:2}")
      local CURRENT=$(( CURRENT - 1 ))
      _arguments '--json[output JSON]' '--check[preview a decision]:decision:(ask deny)' \
        '--interactive[model an interactive host]' '1:provider:(claude codex gemini)'
      ;;
    help)
      local -a words=(ty "${words[@]:2}")
      local CURRENT=$(( CURRENT - 1 ))
      _arguments '--all[show all commands]' '1:command:(approval ls status cc cx claude codex msg message submit clear wait send read install doctor repair uninstall help)'
      ;;
    ls) _arguments '--all[include external agents]' '--json[output JSON]' ;;
    status) _arguments '--json[output JSON]' ;;
    cc|cx|claude|codex)
      if (( $+functions[_tally] )); then
        local -a words=(tally "${words[@]:1}")
        [[ $cmd == cc ]] && words[2]=claude
        [[ $cmd == cx ]] && words[2]=codex
        _tally
      fi
      ;;
    *)
      if (( $+functions[_tally] )); then
        local -a words=(tally "${words[@]:1}")
        _tally
      fi
      ;;
  esac
}

if [[ ${zsh_eval_context[-1]} == loadautofunc ]]; then
  _ty "$@"
elif (( $+functions[compdef] )); then
  compdef _ty ty tally
fi

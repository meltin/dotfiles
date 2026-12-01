#!/bin/bash
# skill-guard.sh の動作確認。bash で実行し、FAIL が出なければよい。
H="$(dirname "$0")/skill-guard.sh"
[[ -f "$H" ]] || H="$(dirname "$0")/executable_skill-guard.sh"
fail=0
t() { # 名前, コマンド, 期待値(deny|pass)
  out=$(jq -n --arg c "$2" '{tool_input:{command:$c}}' | bash "$H")
  got=$([[ -n "$out" ]] && echo deny || echo pass)
  [[ $got == "$3" ]] && echo "ok   $1" || { echo "FAIL $1 ($got)"; fail=1; }
}
t bare-commit    'git commit -m "x"' deny
t chained-commit 'git add a && git commit -q -m "x" && git log -1' deny
t git-C-commit   'git -C /tmp/x commit -m "x"' deny
t env-commit     'GIT_EDITOR=true git commit --amend' deny
t marked-commit  $'git add a && git commit -m "$(cat <<\'EOF\'\nx\n\nbody\nEOF\n)" # via-skill:commit' pass
t bare-pr        'gh pr create -R o/r --title x --body y' deny
t pushed-pr      'git push -q && gh pr create --title x' deny
t marked-pr      'gh pr create --title x --body-file b.md # via-skill:create-pr' pass
t wrong-mark     'gh pr create --title x # via-skill:commit' deny
t in-heredoc     $'cat > note.md <<\'EOF\'\ngit commit -m x\ngh pr create --title y\nEOF' pass
t in-string      'echo "run git commit and gh pr create by the skills"' pass
t log-grep       'git log --grep commit' pass
t other-gh       'gh pr view 1 && gh pr merge 1 --squash' pass
t commit-tree    'git commit-tree abc' pass
exit $fail

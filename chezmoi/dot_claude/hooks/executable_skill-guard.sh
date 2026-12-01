#!/bin/bash
# Claude Code の PreToolUse hook（matcher: Bash）。
# git commit と gh pr create を、commit スキル・create-pr スキルを通さずに打ったときに拒否する。
# スキルの本文が、コマンドの末尾に目印のコメント（# via-skill:commit / # via-skill:create-pr）を
# 付けるよう指示している。目印が無ければ、スキルを読まずに打ったとみなす。
# 文字列やヒアドキュメントの中に出てくるだけのもの（PR 本文に書いた例など）は対象にしない:
# ヒアドキュメントの中身を捨て、; && || | と改行で区切った各コマンドの先頭だけを見る。
# 動作確認: bash ~/.claude/hooks/skill-guard.test.sh
input=$(cat)
cmd=$(jq -r '.tool_input.command // ""' <<<"$input")
[[ "$cmd" == *commit* || "$cmd" == *"pr"*create* ]] || exit 0

# ヒアドキュメントの中身を除き、コマンドの区切りごとに1行にする。
starts=$(awk '
  end != "" { if ($0 == end) end = ""; next }
  { line = $0
    if (match(line, /<<-?[ \t]*["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?/)) {
      tag = substr(line, RSTART, RLENGTH); gsub(/^<<-?[ \t]*["\047]?|["\047]?$/, "", tag); end = tag
    }
    print line }' <<<"$cmd" | sed -E 's/(&&|\|\||;|\|)/\n/g' | sed -E 's/^[[:space:]]+//')

prefix='^(env[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*'
deny() {
  jq -n --arg r "$1" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}
if grep -Eq "${prefix}git([[:space:]]+-[Cc][[:space:]]+[^[:space:]]+)*[[:space:]]+commit([[:space:]]|\$)" <<<"$starts" &&
  [[ "$cmd" != *"# via-skill:commit"* ]]; then
  deny "git commit を直接打っています。commit スキル（Skill: commit）を呼び、その手順どおりにコミットしてください。"
fi
if grep -Eq "${prefix}gh[[:space:]]+pr[[:space:]]+create([[:space:]]|\$)" <<<"$starts" &&
  [[ "$cmd" != *"# via-skill:create-pr"* ]]; then
  deny "gh pr create を直接打っています。create-pr スキル（Skill: create-pr）を呼び、その手順どおりに PR を作ってください。"
fi
exit 0

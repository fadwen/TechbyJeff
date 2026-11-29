# Sourced by the new-post email job in workflows/deploy.yml.
#
# published <rev> <path>
#   True when the post at <rev>:<path> exists and its front matter says draft: false.
#   Only the front matter is read, so a "draft: false" inside a code block in the body
#   never counts. A missing key is NOT treated as published here, even though Hugo would
#   publish it: give every post an explicit draft key, or it is never mailed.
published() {
  git show "$1:$2" 2>/dev/null \
    | awk 'NR==1 && /^---/ {f=1; next} f && /^---/ {exit} f' \
    | grep -Eq '^draft:[[:space:]]*false[[:space:]]*$'
}

# pick_base <after> <fallback>
#   Reads commit SHAs on stdin, newest first: the head commits of this workflow's
#   successful runs. Prints the first one that is a strict ancestor of <after>, which is
#   the last commit known to have deployed and been through the email job. Failing that
#   it prints <fallback> (the push's own "before") if that is a usable commit, and
#   otherwise nothing.
#
#   The push's own "before" is not enough by itself. When the push that publishes a
#   post fails its checks or its deploy, the push that fixes it sees the post as
#   published on both sides and would mail nobody. The same goes for a queued run that
#   GitHub cancels because a newer push arrived. Measuring from the last run that
#   succeeded covers both, and a run whose email job failed is not a success, so the
#   next run looks at its posts again. Send-PostEmail.ps1 never sends a post to the
#   same contact twice, which is what makes looking again safe.
pick_base() {
  local after="$1" fallback="$2" sha
  while read -r sha; do
    [ -n "$sha" ] || continue
    [ "$sha" != "$after" ] || continue
    git cat-file -e "${sha}^{commit}" 2>/dev/null || continue
    if git merge-base --is-ancestor "$sha" "$after" 2>/dev/null; then
      printf '%s\n' "$sha"
      return 0
    fi
  done
  if [ -n "$fallback" ] && git cat-file -e "${fallback}^{commit}" 2>/dev/null; then
    printf '%s\n' "$fallback"
  fi
}

# newly_published <base> <after>
#   Prints the slug of every post that is published at <after> and was not at <base>:
#   a first publish. An edit or a takedown never counts.
newly_published() {
  local base="$1" after="$2" f
  git diff --name-only --no-renames "$base" "$after" -- 'content/posts/*.md' | while read -r f; do
    if published "$after" "$f" && ! published "$base" "$f"; then
      basename "$f" .md
    fi
  done
}

# newly_published_by_push <base> <after> <max>
#   Reads commit SHAs on stdin: the head commits of this workflow's runs, whatever their
#   outcome, plus the push's own "before". They mark where one push ended and the next
#   began. Prints what newly_published <base> <after> would, except that a single push
#   that published more than <max> posts is left out whole, with a warning on stderr.
#
#   That is the bulk guard: a renamed slug looks like a new file to the git diff, so one
#   push of many renames would otherwise mail them all. It has to count per push, not
#   over <base>..<after>. The base is the last run that succeeded, so after a run or two
#   that failed to send, the range holds several pushes' posts, and counting them
#   together would skip a post that came in alone. A skip exits 0, the run goes green,
#   and the base moves past the post for good.
#
#   Pushes are told apart only by the SHAs given. One that is missing (it fell off the
#   end of the runs listed) joins two pushes into one, which can only make the guard
#   stricter, never let more through.
newly_published_by_push() {
  local base="$1" after="$2" max="$3" sha prev
  local -A cut=()
  local -a got
  while read -r sha; do
    [ -n "$sha" ] && cut[$sha]=1
  done
  cut[$after]=1
  prev="$base"
  while read -r sha; do
    [ -n "${cut[$sha]:-}" ] || continue
    mapfile -t got < <(newly_published "$prev" "$sha")
    if [ "${#got[@]}" -gt "$max" ]; then
      echo "::warning::The push ending at ${sha:0:7} published ${#got[@]} posts (${got[*]}). More than ${max} in one push is almost certainly a bulk edit, so none of them were emailed. If they really are new, send each one by hand: Actions, 'Send a post by email', mode live." >&2
    elif [ "${#got[@]}" -gt 0 ]; then
      # Keep only what newly_published <base> <after> would print: a post published here
      # may have gone back to draft in a later push, or have been live at the base and
      # taken down and put back in between.
      for f in "${got[@]}"; do
        if published "$after" "content/posts/${f}.md" && ! published "$base" "content/posts/${f}.md"; then
          printf '%s\n' "$f"
        fi
      done
    fi
    prev="$sha"
  done < <(git rev-list --topo-order --reverse --ancestry-path "${base}..${after}") \
    | awk '!seen[$0]++'
}

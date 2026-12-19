morning_brief() {
  local brief="$STATE_DIR/quality/morning-$today.md" name ident section
  {
    printf '# ملخص الصباح %s · %s\n' "$today" "$(quality_date +%H:%M)"
    while read -r name ident; do
      section="$STATE_DIR/quality"
      if [ "$ident" != - ]; then section="$section/workspaces/$name"; fi
      printf '\n## %s\n' "$name"
      if [ -s "$section/report-$today.md" ]; then
        tail -n +2 "$section/report-$today.md"
      else
        printf 'لم يصل تقرير هذه المساحة بعد\n'
      fi
    done <<<"${slots:-pack -}"
  } >"$brief.tmp"
  mv "$brief.tmp" "$brief"
}

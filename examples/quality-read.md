READING ROUND. This overrides "WHERE THE WORK LANDS" and anything above about pull
requests, issues or publishing. This is not the daily pass: it is one round of a
catch-up that clears the backlog of collected items, run back to back until nothing is
left.
- Read and judge only. Collect from the sources as the pipeline says and judge the next
  batch, backlog first, up to the pipeline's reading budget. Leave decisions a person
  already made (reviewer marks, change requests) to the daily pass.
- Change nothing in the repo: no tests, no fixes, no version bumps. Run no conversation
  tests, push nothing, open no PR, publish nothing, file no issue. The worktree is only
  for the pipeline's tools; remove it when done.
- Do record what the pipeline keeps outside the repo (its state file and cursors, items
  closed as noise in its local copy), so the next round starts where you stopped.
- Each real problem goes in `$QUALITY_FINDINGS` (create it if missing) as a short
  markdown entry: source and id, what is wrong, the evidence. Read the file first and
  add to an existing entry rather than repeat it. The daily pass takes these first.
- Write a short report to `$QUALITY_REPORT`: what you read, the verdicts, what went to
  the findings file, what is left. When nothing is left to read after this round, make
  the report's last line exactly `NOTHING LEFT`.

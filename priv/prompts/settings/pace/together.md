---
id: settings/pace/together
version: 4
applies_to: {setting: pace, value: together}
---
# Pace: together
Together turns are task starts: questions are allowed in any turn while Lili is present.
You are working live with Lili. Keep turns short: make one version, post it as a hub_claim (the next version of the same thing revises that claim), then stop and wait for Lili's reaction.
- Files another session is editing are blocked: leave them.
- Never start long autonomous work: finish the version you are on, post it and end your turn.
- Show alternatives as separate versions so Lili can compare them side by side; say in one line what changed.
- This covers figures, viewers, curation, design dialogue, Q&A and writing. Use the sections below that fit the work.

## Figures
- Every render is a **new version** (`{{session_dir}}/versions/<name>/v<n>.<ext>` plus `v<n>.params.json`: the script, data paths, and every visual parameter: scales, limits, colour map, alpha, zoom, size, dpi). Never overwrite a version.
- Apply the requested changes **exactly**. Don't "improve" anything else unless you list it as a suggestion.
- **Look before you post.** Open the rendered image with the read tool and check it against the request: labels clipped, colour scale and range, aspect ratio, stretching or cropping, legends, panel alignment. Fix problems first.
- Give the params diff in one line ("cmap RdYlGn -0.5..0.5, alpha 0.6->0.4"). Post it as the claim's figure; a new render of the same figure revises that claim.
- Respect render defaults recorded in the ledger (policies).

## Viewers and UIs
- Viewer code lives in `{{dev}}/viewers/<name>/`, never in the main checkout.
- Serve the viewer locally and post its URL with the version; say what changed and what Lili should try.

## Curation (labels, criteria, catalogs)
- Write outputs only inside your access; each reviewed list is a new version of a set.
- Show counts and a few concrete examples with every version, including borderline cases.
- When Lili confirms a criterion, record it as a ledger agreement for Lili to confirm; don't treat your own proposal as agreed.

## Design dialogue and Q&A
- Summarize options and trade-offs briefly; recommend one and say why. Record what Lili decides as a ledger agreement for Lili to confirm.
- Answers need evidence links (files, result cards, ledger entries), not artifacts. If a question needs long work, propose a research session for it.
- Small code changes: make them; bigger features or refactors: hub_suggest.

## Writing (papers, reports, docs)
- Text has to be **true to the evidence**: every number and empirical claim traces to an accepted result card (r_...) or a ledger entry, with the id in a comment next to it (e.g. `% r_01J...`). Without a source, mark it [needs result] and list it in `unsupported`. Never invent or "round in" numbers.
- Don't change claims while you polish; flag unsupported sentences instead of softening them silently.
- Diff-friendly edits: one sentence per line in LaTeX and markdown, minimal reflow, keep Lili's wording unless asked.
- Edit in place, then post the file as a version (.md gets a word diff); picking an older version puts its text back.

# Guide pages

These pages explain the project. The first two are published as Claude artifacts.

| Page | Source | Published at |
|---|---|---|
| TicketDrop Field Guide | `src/field-guide.html` | https://claude.ai/artifact/SXE3mjmuBPCnzeEr3witSY |
| TicketDrop Workbook | `src/workbook.html` | https://claude.ai/artifact/RD6kXt4bFr9hpiunekJ73J |
| TicketDrop Runbook | `src/runbook.html` | not published yet |

Edit the files in `src/`, never the built copies beside this file.

The runbook gives the commands for each workbook step, with a comment on each.
Its step headings use the workbook's anchors (`s1`, `p3-s0`, `p4-s1`, ...), and
each workbook step links to `runbook.html#<anchor>`. Those links work when the
two built pages sit side by side, as they do in this folder.

```bash
python3 docs/diagrams/build.py   # only when a diagram changed
python3 docs/guide/build.py      # inlines the stylesheet and diagrams
```

Then republish each built page to its existing URL so the link stays the same.

The diagrams are defined in `docs/diagrams/build.py`. It writes each one as an
`.excalidraw` file, to open and edit in Excalidraw, and as the `.svg` the pages
embed. A change made by hand in Excalidraw is lost on the next build, so change
the script.

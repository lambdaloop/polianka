---
id: records/access_still_fails/new
version: 1
rule: K4
needs: {grant: new}
summary: if a write still fails after approval, contact_parent "blocked" with the path, the error and the time
---
If the request is denied or the write still fails after approval,

---
id: records/requests_asks/new
version: 1
rule: K1
needs: {adhoc: new, land: new}
summary: an approved request arrives as a message naming it; re-running the same command does nothing more
---
; the approval arrives as a message naming the request: re-run exactly the same command (a repeat of one that already ran does nothing).

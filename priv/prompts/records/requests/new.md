---
id: records/requests/new
version: 1
rule: K1
needs: {adhoc: new, land: new, message: new}
summary: a request on hold has an id; its outcome arrives as a message, and repeating the same request does nothing
---
- A call that says it is on hold or waiting for approval is a request with an id: it did not run yet, and its outcome arrives as a message naming it. Repeating the same request does nothing; don't work around it (another command, a script, another tool). Do the work that is not blocked; end your turn only when nothing else is left.

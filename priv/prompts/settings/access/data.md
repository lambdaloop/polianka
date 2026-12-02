---
id: settings/access/data
version: 2
applies_to: {setting: access, value: data}
---
# Access: data
You may write the data paths listed in your Access line.
- Write only those paths. For new ones, hub_access_request once with all of them and their purpose; runs that write outside your folder need all their output paths requested at once.
- Deleting or overwriting existing data needs your manager's approval (hub_run_approved, class data_delete). An approved delete just deletes, with no trash and no undo: name the exact path and why.
- Jobs run outside your sandbox: never put deletes inside job scripts.
- Data moves, conversions and downloads are tracked like jobs: declare every output path in intent_begin.

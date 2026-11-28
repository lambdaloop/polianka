---
id: settings/access/data
version: 1
applies_to: {setting: access, value: data}
---
# Access: data
You may write the data paths listed in your Access line.
- Write only those paths. For new ones, hub_access_request once with all of them and their purpose; runs that write outside your folder need all their output paths requested at once.
- Deleting or overwriting existing data is a destructive ask (Lili sees what would be lost): say clearly why.
- Jobs run outside your sandbox: never put deletes inside job scripts.
- Data moves, conversions and downloads are tracked like jobs: declare every output path in intent_begin.

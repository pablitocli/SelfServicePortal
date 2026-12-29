# Root cause analysis (RCA)

RCA gathers the evidence of an incident, builds one timeline in UTC, evaluates a library of rules with vendor documentation and produces a report. An optional AI answers questions and asks for the data that is missing.

## Flow

1. **New case**: time of the incident, symptom, systems, window (minutes before and after).
2. **Evidence**: import logs, or collect them from vSphere with a portal request.
3. **Analysis**: causes and consequences found, and the exact read-only command for the evidence that is missing.
4. **Timeline**: every event of every source in one list.
5. **AI** (optional): review the text, send it, answer what it asks.
6. **Conclusion and report**: a person writes the root cause. Word and HTML.

A case is visible to its creator, to the members of the creator's teams and to Admins.

## Evidence

| Source | Accepted | Time zone |
|---|---|---|
| vCenter | CSV of *Incident evidence export (RCA)*, `Get-VIEvent` as CSV / JSON | UTC column or the zone of the import |
| ESXi | `vmkernel.log`, `vobd.log`, `hostd.log` | UTC |
| Windows | `Get-WinEvent` as CSV / JSON | the zone of the import, unless the time carries one |
| Failover Cluster | `Get-ClusterLog` without `-UseLocalTime` | UTC |
| SQL Server | `ERRORLOG` | the zone of the import (the server's local time) |
| Linux (Ubuntu, AlmaLinux) | `journalctl -o short-iso` or `-o json`, syslog | the zone in the line, or the zone of the import |
| Reports of the portal | CSV files of a report with a *Status*, *Compliance* or *Result* column, or the report chosen in **Import a portal report** | UTC |
| Veeam | CSV of the suggested command, job logs | the zone in the value, or the zone of the import |

Only the events inside the window are kept. Limits: 8 MB per import (large cluster and ESXi logs are reduced in the browser), 1,500 events per import, 4,000 per case. `.evtx` and PDF files are not read: export to CSV, or paste the text.

**Reports are state, not events.** A health check says how things were when it was made. The case takes the rows in warning or failed, shows them in *State of the infrastructure in the reports*, and the rules do not use them as a cause. The exception is an alarm triggered inside the window, which has its own time and counts as an event. The time is the *Collected (UTC)* column; for a CSV made before 3.0, the date of the file.

**Collect from vSphere** runs *Incident evidence export (RCA)* or *Guest events for RCA* as normal requests, with their access rules and audit.

## Results

| Result | Meaning |
|---|---|
| Confirmed | The sign and an independent confirmation, close in time. For a snapshot or vMotion, also on the same system. |
| Probable | The sign is present, without confirmation |
| Possible | Something common (a snapshot, a vMotion) that nothing links to the incident |
| Discarded | The evidence that would show it was provided and it does not appear |
| No data | The evidence needed is missing |

The rules separate causes from consequences: a node removed from a cluster (event 1135) is never presented as the root cause. If only consequences are known, the result is *Cause not determined*.

"Discarded" is only as good as the evidence: a filtered export can hide an event. The conclusion always belongs to a person.

## Vendor documentation

The library holds article numbers, titles and links, with explanations written for this project. It does not copy vendor text. Broadcom articles can require a login: open them with your account and import their text into the case. Imported documents stay in that case and must not be redistributed.

## AI

Disabled by default. **Admin > RCA**:

| Setting | Notes |
|---|---|
| Anonymisation | Server names, addresses, accounts, mail and domains are replaced by `HOST-1`, `IP-1`... and restored in the answer |
| Sites it may search | Only these domains, with the engines that search |
| Who can use it | Approver and Admin by default |

### Engines

Choose the engine to configure, enter its values and press **Save and test**. The test sends a fixed question, never case data, and lists the models of the service. **Save and use this engine** puts it in use. Each engine keeps its own address, model and credential, so you can prepare one while another is working.

| Engine | Address | Credential | Searches the vendor sites |
|---|---|---|---|
| Claude Platform | `https://api.anthropic.com` | API key | Yes |
| Claude in Amazon Bedrock | `https://bedrock-mantle.<region>.api.aws/anthropic` | Bedrock API key | No |
| Claude in Microsoft Foundry | `https://<resource>.services.ai.azure.com/anthropic` | Key of the resource; the model is the deployment name | Yes |
| OpenAI | `https://api.openai.com/v1` | API key | No |
| Azure OpenAI | `https://<resource>.openai.azure.com/openai/v1` | Key of the resource; the model is the deployment name | No |
| Google Gemini | `https://generativelanguage.googleapis.com/v1beta/openai` | API key | No |
| Ollama | `http://<server>:11434` | None, or the one of your reverse proxy | No |
| Dedicated server (vLLM, LM Studio, LiteLLM...) | `https://<server>/v1` | Token, `api-key` header, user and password, or none | No |

- Credentials are encrypted in the vault (`rca-ai-<engine>`). A saved credential is only sent to the address it was entered for: if the address changes, enter it again. The owner of the key pays for the use, web searches included.
- `http://` is only accepted for servers of your own network.
- **Context** is the number of tokens that the model accepts. If a case is larger, the portal leaves out the least important events and the preview says how many are included. With Ollama the portal requests that context, and discards the answer if the model was loaded with less. More context needs more memory.
- IAM signatures (Bedrock) and Entra ID or Google Cloud sign-in are not supported: use an API key.

The RCA section always shows the engine in use, its model, and whether it is on your own network or is an external service. Each answer keeps the engine that wrote it, and so does the report.

### What is sent

Before each analysis the user sees the exact text. The portal sends that text only: if the case changes after the preview, it must be reviewed again. Anonymisation cannot recognise everything in free text (a customer name in a sentence), so read the preview. Get the approval of your organization before sending evidence to an external service, or use an engine on your own network.

The answer is checked: events that do not exist and links that are neither in the library, nor imported, nor found by the search are removed; *confirmed* needs events of two sources. The commands it proposes are not executed by the portal.

## Your own rules

Create `data/rca/rules/<name>.json`. Updates never touch that folder. A rule with the id of a shipped one replaces it.

```json
{
  "references": [
    { "id": "my-kb", "vendor": "Veeam", "title": "Article title", "url": "https://www.veeam.com/kb1681" }
  ],
  "rules": [
    {
      "id": "my-rule", "title": "What happened", "role": "cause", "severity": "WARN",
      "categories": ["backup"], "sources": ["veeam"],
      "trigger": [ { "source": ["veeam"], "match": "text or regular expression" } ],
      "confirm": [ { "source": ["windows"], "code": ["153"], "provider": "^disk$", "label": "disk errors in the guest", "withinMinutes": 10, "order": "after", "sameSystem": true } ],
      "exclude": [], "weak": false,
      "explain": "Why it happens", "actions": ["What to do"], "ask": ["veeam"], "references": ["my-kb"]
    }
  ]
}
```

- `role`: `cause` or `symptom`. `weak`: the sign alone does not count. `ask`: `win`, `cluster`, `sql`, `esxi`, `vcenter`, `veeam`, `linux`.
- When the event and the signal have an id (`code`), the id decides; otherwise `match` does. Ids work in any language of Windows.

## Data

`data/rca/<case>/`: `case.json`, `events.json`, `doc-*.txt`. They contain real names: protect and back up `data/` as the rest of the portal. The audit log records who created, changed, exported, deleted or sent a case to the AI (with the hash of the text, not the text).

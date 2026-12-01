# Security Incident Post-Mortem Template

## Incident details

| Field           | Value                            |
| --------------- | -------------------------------- |
| Detected (UTC)  | [date, time]                     |
| Contained (UTC) | [date, time]                     |
| Resolved (UTC)  | [date, time]                     |
| Severity        | [Critical / High / Medium / Low] |
| Affected vaults | [vault name, package ID]         |
| Vault paused    | [Yes / No]                       |
| Status          | [Open / Closed]                  |

**Summary:** [Two sentences. What occurred. What the effect was.]

**Impact:**

| Item                | Value            |
| ------------------- | ---------------- |
| Funds affected      | [amount, asset]  |
| Depositors affected | [number]         |
| Duration of pause   | [hours, minutes] |

## 1. Cause

**Root cause:** [One sentence. The defect or failure that made the incident possible.]

**Category:** [Move package defect / Key or signer compromise / Operator error / Integrated protocol or asset / Oracle or NAV / Frontend or infrastructure / Other]

**Trigger:** [The event or transaction that started the incident. Include the transaction digest.]

**Timeline (UTC):**

| Time   | Event   | Evidence                        |
| ------ | ------- | ------------------------------- |
| [time] | [event] | [transaction digest, log, link] |

## 2. Remediation

**Containment (completed):**

| Action                                                             | Performed by | Time (UTC) | Transaction digest |
| ------------------------------------------------------------------ | ------------ | ---------- | ------------------ |
| [Pause vault / revoke role / rotate key / return capital to vault] | [role, name] | [time]     | [digest]           |

**Unpause:** [Conditions for unpause. Owner approval (2-of-3 policy), date, transaction digest.]

**Preventive action:** [The change that stops a recurrence. Owner, due date.]

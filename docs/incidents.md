# Incidents and lessons

The agents keep no memory of their own. The repositories and the cluster are the truth about the
systems: a copy would drift, and agents follow a stale document over the code. What Git lacks is
the record of what happened while the systems ran, and it goes in two places:

| What | Where | Changed by |
| --- | --- | --- |
| An incident, from its first signal to its post-mortem | One issue in the private infra repository, labels `ops` and `incident` | Ops |
| A durable lesson: how to diagnose or repair, a known problem | `docs/runbook.md` of the project, through a pull request | Dev, on its own or on an Ops issue that states the lesson; the owner merges |

An incident is a dated event: it never becomes false. The runbook, which must stay true, changes
only through a reviewed pull request.

Incident issues stay in the private infra repository: they describe the installation, which
`ai-factory` and public projects must never do.

## Incident issue

- Labels: `ops` and `incident` (see [Ops findings](product-spec.md#ops-and-dev-agents)), a
  severity, and `service:<name>` for each service affected.
- Body: symptoms, signals, start time, then the post-mortem when it is resolved: cause, impact,
  what repaired it, what did not, and how to recognize a recurrence.
- Comments: Ops records what it checks and finds, as it goes, and the fix it proposes. Dev
  implements it and posts the link of its pull request in the issue; the pull request names no
  instance detail and does not refer to the private issue. The issue is not a conversation
  between agents.
- Ops closes the issue once the service is back and the post-mortem written.

## Rules for the agents

1. The running system and the code are the truth. A runbook, an incident or a lesson is a lead to
   check, never a reason to act without checking.
2. Before investigating an incident, read the runbook of the project and search the closed
   incidents of the same service. Reuse a past fix only after checking that the cause is the same.
3. Nothing that exists in Git is copied into an issue: link to it.
4. A lesson goes into the runbook only once established, in the place where it applies; a wrong
   or outdated statement is corrected or removed, not kept beside the right one.
5. Never write a secret or a personal address.

## Checks

Planned with Ops: the issue template, an automatic check that reopens an incident closed without
its post-mortem, and a dead-link check on the runbooks.

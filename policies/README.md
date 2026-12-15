# policies

Cluster policies that enforce the factory's guardrails, for example rejecting any resource
outside the bounds a project declares in its `factory.yaml`, even after a merge. The proposed
engine is Kyverno, with a few rules in `audit` mode in v1. Changes here require the owner's
review (see [CODEOWNERS](../CODEOWNERS)).

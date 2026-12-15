# apps

The Argo CD applications of the factory, one per component (monitoring, agents, wiki, and so
on). The root application in [`bootstrap/`](../bootstrap/) deploys them, ordered by sync
waves: CRDs and cert-manager first, then the factory's tools, then the agents. Each
application points to an official chart or to a chart in [`charts/`](../charts/), with its
defaults from [`values/`](../values/).

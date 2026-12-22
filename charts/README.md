# charts

In-house Helm charts, written only for the factory's own components (the Ops and Dev agents,
any tool without an official chart, and the factory's own content for a tool, such as the
dashboards and scrape targets of [`factory-monitoring`](factory-monitoring/), see
[docs/dashboards.md](../docs/dashboards.md)). Third-party tools use their official charts with
values from [`values/`](../values/); there is no single umbrella chart, so each component is
deployed and upgraded on its own.

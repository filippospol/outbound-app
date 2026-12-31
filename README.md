<table border="0">
  <tr>
    <td valign="middle">
      <img src="docs/icon.png" alt="Outbound App logo" width="96" />
    </td>
    <td valign="middle">
      <h1>Outbound App</h1>
      <img src="https://img.shields.io/github/last-commit/filippospol/outbound-app" alt="Last commit" />
      <img src="https://github.com/filippospol/outbound-app/actions/workflows/outbound-comms-analysis-data.yml/badge.svg" alt="Pipeline status" />
    </td>
  </tr>
</table>

Outbound App is where the Outbound team's call logs turn into answers. A dashboard tracks every campaign as it happens: who was called, who picked up, how each agent and campaign is performing, with the full history a filter away. It also screens customers against the exclusion rules and ranks who is worth calling next. Behind it, a GitHub Actions pipeline runs daily: it pulls the latest call logs, cleans and validates them (with a guard that flags bad imports before anyone has to find them the hard way), and commits the data the dashboard reads. The dashboard is a static page served from GitHub Pages at https://filippospol.github.io/outbound-app/, so anyone on the team opens it in a browser with no login, and each daily run redeploys it with fresh numbers. It's the team's single view of the calling operation: the campaigns, the agents, the calls worth making next.

## License

MIT, see [LICENSE](LICENSE).

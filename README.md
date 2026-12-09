# Grafana Dashboard for Veeam Backup & Replication REST API

![Veeam Backup & Replication dashboard in Grafana](https://jorgedelacruz.uk/wp-content/uploads/2023/05/grafana-veeam-api-001-1.jpg)

The Bash collector reads job sessions, managed servers, repositories, proxies and restore points from Veeam Backup & Replication and writes them to InfluxDB 2.x. The Grafana dashboard queries that bucket using Flux. This release supports **Veeam Backup & Replication 13.2** (build `13.2.0.193`) and uses REST API version `1.3-rev3`. See [Veeam build numbers](https://www.veeam.com/kb2680) and the [original setup article](https://jorgedelacruz.uk/2023/05/31/looking-for-the-perfect-dashboard-influxdb-telegraf-and-grafana-part-xliv-monitoring-veeam-backup-replication-api/).

### Getting started

1. Download the [standalone Bash collector](veeam_backup_and_replication.sh) to a Linux host with Bash 4.4 or later, curl, jq 1.6 or later, and GNU coreutils.
2. Edit the **Configuration** block at the top of the script. Set your VBR hostname and REST API port (default `9419`), then your InfluxDB URL, port, organization, bucket and write token. When upgrading, copy your existing configuration values, including the bucket and VBR hostname, into the new script. Keep `veeamAPIVersion="1.3-rev3"`.
3. Choose one of the authentication methods below, then run the collector:

   ```bash
   chmod 700 veeam_backup_and_replication.sh
   ./veeam_backup_and_replication.sh
   ```

4. Import the [dashboard JSON](Grafana%20Dashboard%20for%20Veeam%20Backup%20%26%20Replication.json) into Grafana. Select an InfluxDB **Flux** data source with read access and set its default bucket to the collector's bucket. The dashboard uses the original UID, so importing it can update an existing dashboard.
5. Schedule the collector with cron. For a script installed in `/opt/veeam-grafana`, this runs it every 30 minutes:

   ```cron
   */30 * * * * /opt/veeam-grafana/veeam_backup_and_replication.sh
   ```

### Authentication

- **Username and password** (default): leave `veeamAuthMode="password"` and set `veeamUsername` and `veeamPassword`.
- **VBR app registration**: set `veeamAuthMode="app"`, `veeamClientId` (the full client ID, including its `urn:` prefix) and `veeamClientSecret`.

If an app receives HTTP 403 for server information, users or roles, the collector logs the affected endpoint and continues collecting workload and infrastructure data. When server information is restricted, the build displays as `Unavailable`.

### Troubleshooting

- `./veeam_backup_and_replication.sh --check-api` checks read access to all ten VBR endpoints. A nonzero exit means at least one check failed.
- `./veeam_backup_and_replication.sh --dry-run > preview.lp` collects metrics and saves the InfluxDB line protocol locally. Endpoint and measurement progress stays visible in the terminal. Neither command writes to InfluxDB.

Please [open an issue](https://github.com/jorgedlcruz/veeam-backup-and-replication-grafana/issues) with feedback or problems.

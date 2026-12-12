# Drift telemetry relay

Deploy the WSGI app with Python 3.11 or later. Set a fresh US PostHog project
token in the server's secret store as `DRIFT_POSTHOG_PROJECT_TOKEN`. Keep it
out of client builds, source, command arguments, and logs.

Run one WSGI worker to share the in-memory limits across threads. For example,
from this directory with Gunicorn installed:

```sh
gunicorn --bind 127.0.0.1:8080 --workers 1 --threads 4 relay:application
```

Expose only `POST /telemetry` through an HTTPS reverse proxy. Keep the WSGI
port private. Set a 1 KiB body limit and have the proxy overwrite
`X-Real-IP` with the connecting client address. For example, within an
existing Nginx TLS virtual host:

```nginx
location = /telemetry {
    client_max_body_size 1k;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_pass http://127.0.0.1:8080;
}
```

The relay accepts at most 60 events per IP per minute and 10,000 total per UTC
day per worker. A restart resets the counters. Use a shared durable limiter
before running multiple workers or replicas. Configure proxy-level request
limits as well to bound traffic that never reaches event validation.

Set `DRIFT_TELEMETRY_URL` to your real HTTPS URL ending in `/telemetry`
when packaging Drift with `package-dmg.sh` or `package-dev-app.sh`. That URL
is the only analytics configuration bundled in the app. To complete the
cutover, verify an opt-in event reaches the new PostHog project, then retire
the old token or its ingestion project. Already-distributed builds still
contain the old token.

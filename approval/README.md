# Focus stop approval service

One deployment pairs a Focus installation with one approver. Host the Python WSGI app behind HTTPS with a dedicated service account and a persistent, private directory for its SQLite database. Configure the email address of someone who has agreed to review requests.

Set these environment variables on the host:

| Variable | Value |
| --- | --- |
| `FOCUS_APPROVAL_ORIGIN` | Public HTTPS origin, with no path |
| `FOCUS_APPROVAL_DB` | Path to a SQLite database in the private, persistent directory |
| `FOCUS_DEVICE_TOKEN` | Random device secret. Generate it with `openssl rand -hex 32` |
| `FOCUS_APPROVER_EMAIL` | Address that receives review links |
| `FOCUS_SMTP_HOST` | SMTP sender's implicit-TLS hostname |
| `FOCUS_SMTP_PORT` | Implicit-TLS port, defaults to 465 |
| `FOCUS_SMTP_USER` | SMTP username |
| `FOCUS_SMTP_PASSWORD` | SMTP credential, stored in the host's secret settings |
| `FOCUS_SMTP_FROM` | Sender address authorized by the SMTP provider |

Serve `approval.service:application` with a production WSGI server on the private listener behind your HTTPS proxy. Disable access logs that include the full URL for `/review/*`. Review links are private and expire after 24 hours. Run one deployment per approver and keep the database accessible only to the service account.

In **Settings → Stop Approval**, enter the public HTTPS URL and the device token. Keep the service hostname reachable during the block. For an allowlist block, add that hostname to the blocklist editor's allowed entries before starting. Start a new block after pairing so the privileged blocker can record its approval commitment. A block started before pairing continues under its original rules.

Run the approval flow tests with `python3 -m unittest approval.test_service`. Tests simulate the email transport.

# Agent Activity Events

The agent (Linux and Windows, the same code) reports meaningful server lifecycle events to the GSE Panel activity log. It
does not send routine XML-RPC chatter, file reads, status polls with no state change, or every local agent log line.

## Configuration

Set these values in `Cfg/Config.pm` under the selected install directory:

```perl
agent_event_url => 'https://panel.example.com/agent_event_receiver.php',
remote_server_id => '1',
```

If `agent_event_url` is empty, the agent attempts to derive it from `web_api_url`. The `key` value must match the Panel
remote server encryption key because it is used to sign event payloads.

## Authentication

Events are JSON POST requests signed with HMAC-SHA256:

- `X-GSP-Agent-Id`: Panel `remote_server_id`
- `X-GSP-Agent-Timestamp`: Unix timestamp
- `X-GSP-Agent-Signature`: `sha256=` plus HMAC of `timestamp.body`

The `X-GSP-*` header names are retained as protocol compatibility identifiers.

The Panel validates the signature, remote server identity, event type, severity, and `home_id` ownership before writing the
activity log. It then tells the users assigned to the server (an unread notice in the panel, and a push when ntfy is on):
a crash or a server that could not be started, restarted or stopped is a high priority notice, a normal start or stop a
low priority one.

## Offline Queue

If the Panel is unavailable, the agent appends events to:

```text
events/pending-events.jsonl
```

The queue is retried after later successful event deliveries and rotates when it exceeds 1 MB. An event the Panel refuses
with HTTP 400 (a type or field it does not accept) is logged and dropped, because sending it again cannot succeed. Server
start, stop, and restart operations do not wait on Panel event delivery.

## Where the events come from

Every change of a game server's state goes through one place in the shared game manager (`GameManager.pm`, `_set`, the same
file in both agents). `state_change_event` there decides which event a change means and the agent sends it with
`queue_agent_event`:

| State change | Event | Severity |
| --- | --- | --- |
| STARTING to RUNNING (port answers), or a running game adopted | `server_start_confirmed` | info |
| RUNNING to CRASHED (process died, or port closed for three checks) | `server_crash_detected` | error |
| CRASHED to STARTING (automatic restart) | `automatic_restart_started` | warning |
| STARTING to RUNNING after a crash | `automatic_restart_succeeded` | info |
| to FAILED after a crash (restart limit, or the restart did not come up) | `automatic_restart_failed` | error |
| to FAILED otherwise (no port, executable missing, start attempts used up) | `server_start_failed` | error |
| STARTING to HUNG (no answer on the port within the start timeout) | `server_unresponsive` | warning |
| to STOPPING (stop requested, port still in use) | `server_stop_failed` | error |
| to STOPPED (from a state where something could run) | `server_stop_confirmed` | info |

A server's bot (`<id>-bot`) reports nothing. There is no `server_port_restored`: a port that stays closed for three checks
counts as a crash, and its return is `automatic_restart_succeeded`.

Other events, sent by the request that causes them: `server_force_stop_confirmed` / `server_force_stop_failed` (Force Stop),
`scheduled_restart_*` and `automatic_restart_*` from a Restart request with that restart reason, and on Linux
`server_process_started` when a container game starts.

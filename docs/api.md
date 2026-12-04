# REST API and MCP server

vela ships a small service so a person, a script or an AI agent can read, explain, preview and change path rules without
writing SQL or editing a CI/CD variable by hand. It is optional. The pre-receive hook and the overlay enforce the rules
whether or not this service is running.

Two front ends share one core: a REST API (`bin/vela-api`) and an MCP server over stdio (`bin/vela-mcp`). Both use
Ruby's standard library only, so there is nothing to install beyond Ruby 3.3 or newer.

## What it can and cannot do

- It reads and writes the rules in the project CI/CD variable `VELA_PATH_POLICY`, the same place the server hook reads
  them. It needs only GitLab's REST API, so it works on any GitLab CE version and install method the hook supports.
- It does **not** hide anything from `git clone` or `git fetch`, and it never grants access GitLab does not already
  grant. Every answer carries a `limits` list that says so.
- Encrypted folders are shown (`encryption_status`) but not changed yet. Use `vela-crypt` and the policy's `encrypted`
  list as described in [encryption.md](./encryption.md).

## Who may do what

The caller sends their **own GitLab token**. GitLab says who they are and what role they hold; vela has no accounts.

| Role on the project | Can do |
|---|---|
| Not a member below Reporter | Nothing. The project is reported as not found |
| Reporter, Developer | `status`, `list_rules`, `explain` for themselves, `encryption_status`. They see only rules for paths they can view. Needs the service token |
| Maintainer | Same, and reads the policy with their own token |
| Owner or administrator | Also `explain` for anyone, `preview_change`, `apply_change`, `audit` |

Writes go to GitLab with the caller's token, so vela never holds more power than the person using it. The optional
service token (`VELA_TOKEN`, the one the hook uses) is only for reading the policy below Maintainer and for checking
other people's group membership.

## Changing rules is two steps

1. `preview_change` with a list of operations. It validates the whole rule set, changes nothing, and returns a **plan**
   with the diff, who gains or loses which level on each touched path (`effects`), and a `locked_out` list.
   Owners and administrators are never restricted by rules, so they are left out of the effects.
2. Show `locked_out` to the person who asked and get a yes, then `apply_change` with the plan.

A plan is signed, expires in 10 minutes, and is tied to the project, the caller and the exact policy it was made from.
If anyone changed the policy in between, apply fails with `policy_changed` and you preview again.

Operations: `add_rule {path, type: dir|file, principal, levels, effect}`, `remove_rule {path, principal}`,
`set_enabled {enabled}`. A principal is `{"user": "alice"}` or `{"group": "dev/frontend"}`. A project with no policy yet
gets one created **disabled**; add `set_enabled` to switch it on.

## REST API

```bash
export VELA_GITLAB_URL=https://git.example.com
export VELA_API_SECRET=$(openssl rand -hex 32)   # signs plan tokens, 32 or more characters
export VELA_AUDIT_LOG=/var/lib/vela/audit.jsonl   # optional, append only
bin/vela-api                                      # listens on 127.0.0.1:8787, put TLS in front of it
```

Optional: `VELA_TOKEN` (service token), `VELA_API_BIND`, `VELA_API_PORT`.

| Method and path | Does |
|---|---|
| `GET /api/v1/projects/{p}` | status |
| `GET /api/v1/projects/{p}/rules` | list rules |
| `POST /api/v1/projects/{p}/explain` | `{"user": "bob", "path": "frontend/app.js"}` |
| `POST /api/v1/projects/{p}/changes` | preview, body `{"ops": [...]}` |
| `POST /api/v1/projects/{p}/changes/apply` | apply, body `{"plan": "..."}` |
| `GET /api/v1/projects/{p}/audit` | recent changes (Owner or admin) |
| `GET /api/v1/projects/{p}/encryption` | encrypted folders and recipient count |
| `GET /healthz`, `GET /version` | no token needed |

`{p}` is the numeric project id or the URL-encoded path (`avytrix%2Fvela`). Send `Authorization: Bearer <GitLab token>`.

```bash
curl -s -H "Authorization: Bearer $GITLAB_TOKEN" \
  -d '{"ops":[{"op":"add_rule","path":"docs/private","principal":{"user":"alice"},"levels":["view","read","write"]}]}' \
  http://127.0.0.1:8787/api/v1/projects/avytrix%2Fvela/changes
```

Errors are `application/problem+json` with a stable `code`: `invalid_request`, `unauthenticated`, `forbidden`,
`not_found`, `policy_changed`, `plan_expired`, `too_large`, `invalid_rule`, `rate_limited`, `policy_unreadable`,
`backend_unavailable`. An unreadable policy is an error, never an empty list. Requests are limited to 256 KB and 120 a
minute per token. The server is plain HTTP, so run it on localhost or behind a reverse proxy with TLS.

## MCP server

```json
{
  "mcpServers": {
    "vela": {
      "command": "/path/to/vela/bin/vela-mcp",
      "env": { "VELA_GITLAB_URL": "https://git.example.com", "GITLAB_TOKEN": "<your own token>" }
    }
  }
}
```

Tools: `vela_status`, `vela_list_rules`, `vela_explain`, `vela_preview_change`, `vela_apply_change`, `vela_audit`,
`vela_encryption_status`. Every tool takes a `project`. Read tools are marked read-only; `vela_apply_change` is marked
destructive and accepts only a plan from `vela_preview_change`, so an agent cannot apply without previewing first.
A failed call comes back as a tool result with `isError: true` and the same `code`, so the agent can read it.
Resources `vela://docs/semantics` and `vela://docs/limits` give the rule semantics and the known limits word for word.

## Tests

`bin/test` runs `test/api_core_test.rb`, `test/api_mcp_test.rb` and `test/api_rest_test.rb` against an in-memory GitLab
stand-in. They cover access by role, filtering of hidden path names, the plan and apply checks, and a real socket.
They cannot prove GitLab's own behaviour. Run the API against a throwaway GitLab (`dev/up.sh`) before trusting it on a
real server.
